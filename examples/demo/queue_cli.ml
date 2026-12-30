open Cmdliner
open Cli_output
module P = Framework_db.Postgres
module Service = Demo_work_submission
module D = Queue_declaration
let ( let* ) = Result.bind

let local_refusal = "Queue operations require development or test"
let local_environment ?(production_message=local_refusal) () = match Sys.getenv_opt "FRAMEWORK_ENV" with
  | Some ("development" | "test") -> Ok ()
  | Some "production" | None -> fail 3 "production_guard" production_message
  | Some _ -> fail 2 "invalid_environment" "Invalid framework environment"

module Binding = Framework_db.Connection_binding
let producer = Binding.local_runtime ~name:"queue_producer" ~setting:"FRAMEWORK_QUEUE_PRODUCER_DATABASE_URL" ~user:"framework_producer"
let worker = Binding.local_runtime ~name:"queue_worker" ~setting:"FRAMEWORK_QUEUE_WORKER_DATABASE_URL" ~user:"framework_worker"
let retry_binding = Binding.local_runtime ~name:"queue_retry" ~setting:"FRAMEWORK_QUEUE_RETRY_DATABASE_URL" ~user:"framework_queue_retry"
let maintenance = Binding.local_runtime ~name:"queue_maintenance" ~setting:"FRAMEWORK_QUEUE_MAINTENANCE_DATABASE_URL" ~user:"framework_maintenance"

let local_config binding =
  match Binding.resolve ~read:Sys.getenv_opt binding with
  | Ok config -> Ok config
  | Error Invalid -> fail 2 "invalid_configuration" "Invalid local queue database configuration"
  | Error Missing -> fail 2 "missing_configuration" "Dedicated queue database configuration is required"

let phase_name : Queue_lifecycle.phase -> string = function
  | Waiting -> "waiting"
  | Leased _ -> "leased"
  | Terminal Succeeded -> "succeeded"
  | Terminal Rejected -> "rejected"
  | Terminal Exhausted -> "exhausted"
  | Terminal (Quarantined Invalid_payload) -> "quarantined_invalid_payload"
  | Terminal (Quarantined Invalid_record) -> "quarantined_invalid_record"

let invalid_input () = fail 2 "invalid_input" "Invalid queue request"

let result = function
  | Service.Committed {phase; receipt_present} ->
      Ok (`Assoc ["status", `String "committed"; "phase", `String (phase_name phase);
                  "receipt_present", `Bool receipt_present])
  | Committed_pruned {receipt_present} ->
      Ok (`Assoc ["status", `String "committed_pruned"; "receipt_present", `Bool receipt_present])
  | Not_observed -> Ok (`Assoc ["status", `String "not_observed"])
  | Conflict -> fail 4 "conflict" "Operation identifier belongs to a different intent"
  | Indeterminate -> fail 4 "indeterminate" "Queue evidence is indeterminate"
  | Invalid -> invalid_input ()
  | Full -> fail 4 "full" "Queue capacity reached"
  | Commit_unknown -> fail 4 "commit_unknown" "Commit outcome unknown. Inspect status before further action."
  | Unavailable -> fail 4 "unavailable" "Queue service unavailable"

type operation = Submit | Status
let name = function Submit -> "queue:submit" | Status -> "queue:status"

(* Queue and event commands run only in development or test. The registry
   refuses production before the body, unaudited, with the production_guard
   envelope and the same message the body's [local_environment] returns, and
   an invalid FRAMEWORK_ENV with the same invalid_environment envelope; the
   bodies keep their own refusals. In development and test the writes are
   audited and the reads are read-class invocations. *)
let local_write ?(refusal = local_refusal) ~name ~doc term =
  Cli_command.make_write ~name ~doc ~flags:Migration_cli.flags ~json:Migration_cli.json ~scope:(Local_only refusal)
    Term.(const (fun run ~force:_ ~pretend:_ -> run ()) $ term)

let local_read ?(refusal = local_refusal) ?locking ~name ~doc term =
  Cli_command.make_read ?locking ~name ~doc ~json:Migration_cli.json ~scope:(Local_read refusal) term

let with_local_pool ~config ~on_error f =
  try Eio_main.run @@ fun env ->
    match P.with_pool ~stdenv:(env :> Caqti_eio.stdenv) config (fun pool -> Ok (f env pool)) with
    | Ok outcome -> outcome
    | Error _ -> on_error ()
  with Eio.Exn.Io _ | Unix.Unix_error _ | Failure _ -> on_error ()

let run operation registry operation_id mode delay_ms json () =
  let execute () =
    let* () = local_environment () in
    let* mode = match D.Codec.decode (D.codec Service.job) mode with
      | Some mode when Service.valid_request ~operation_id ~delay_ms -> Ok mode
      | _ -> invalid_input () in
    let* config = local_config producer in
    let unavailable = match operation with Submit -> Service.Unavailable | Status -> Service.Indeterminate in
    let call = match operation with Submit -> Service.submit | Status -> Service.status in
    with_local_pool ~config ~on_error:(fun () -> result unavailable) (fun _env pool ->
      match Service.bind ~pool registry with
      | Error _ -> fail 2 "invalid_job_registry" "Invalid job registry"
      | Ok service -> result (call service ~operation_id mode ~delay_ms)) in
  emit ~json (name operation) (execute ())

let invalid_limit () = fail 2 "invalid_limit" "Prune limit must be between 1 and 32"

let prune limit json () =
  let execute () =
    let* () = local_environment () in
    let* () = if Queue_maintenance.valid_limit limit then Ok () else invalid_limit () in
    let* config = local_config maintenance in
    with_local_pool ~config ~on_error:(fun () -> fail 4 "indeterminate" "Retention outcome is indeterminate")
      (fun _env pool ->
        let report = Demo_application_jobs.prune ~pool ~limit in
        let* stop = match report.stop with
          | Empty -> Ok "empty" | Limit -> Ok "limit"
          | Retention_blocked -> Ok "retention_blocked" | Repair_required -> Ok "repair_required"
          | Indeterminate -> Ok "indeterminate" | Unavailable -> Ok "unavailable"
          | Invalid_limit -> invalid_limit () in
        Ok (`Assoc ["pruned", `Int report.pruned; "stop", `String stop])) in
  emit ~json "queue:prune" (execute ())

let prune_command =
  let limit = Arg.(value & opt int 32 & info ["limit"] ~docv:"N" ~doc:"Remove at most N eligible jobs (1–32).") in
  local_write ~name:"queue:prune" ~doc:"Prune eligible terminal jobs and mark their retained evidence."
    Term.(const prune $ limit $ Migration_cli.json)

let failed_failure : Queue_maintenance.failure -> string = function
  | Rejected -> "rejected"
  | Exhausted -> "exhausted"
  | Quarantined Invalid_payload -> "quarantined_invalid_payload"
  | Quarantined Invalid_record -> "quarantined_invalid_record"

let failed_entry (job : Queue_maintenance.failed_job) =
  let declaration = match job.job with
    | None -> `Null
    | Some (name,version) -> `Assoc ["name",`String name; "version",`Int version] in
  let ms time = `Int (Int64.to_int (Framework_db.Db_time.to_epoch_ms time)) in
  `Assoc ["id",`String (Int64.to_string job.id); "job",declaration;
          "failure",`String (failed_failure job.failure); "attempts",`Int job.attempts;
          "failed_at_ms",ms job.failed_at; "prune_after_ms",ms job.prune_after]

let failed registry limit before json () =
  let invalid_before () = fail 2 "invalid_before" "Use a positive canonical decimal job ID" in
  let execute () =
    let* () = local_environment () in
    let* before = match before with
      | None -> Ok None
      | Some text ->
          (match Int64.of_string_opt text with
           | Some id when id > 0L && Int64.to_string id = text -> Ok (Some id)
           | _ -> invalid_before ()) in
    let* request = match Queue_maintenance.failed_request ?before ~limit () with
      | Ok request -> Ok request
      | Error `Invalid_before -> invalid_before ()
      | Error `Invalid_limit -> fail 2 "invalid_limit" "Failed-job limit must be between 1 and 32" in
    let* config = local_config maintenance in
    let unavailable () = fail 4 "unavailable" "Failed-job inspection unavailable" in
    with_local_pool ~config ~on_error:unavailable (fun _env pool ->
      match Queue_maintenance.failed ~pool ~registry request with
      | Error Framework_db.Error.Invalid_data ->
          fail 4 "repair_required" "Stored failed-job metadata requires repair"
      | Error _ -> unavailable ()
      | Ok page ->
          let continuation = Option.fold ~none:`Null ~some:(fun id -> `String (Int64.to_string id)) page.next_before in
          Ok (`Assoc ["jobs",`List (List.map failed_entry page.jobs); "next_before",continuation])) in
  emit ~json "queue:failed" (execute ())

let failed_command registry =
  let limit = Arg.(value & opt int 32 & info ["limit"] ~docv:"N" ~doc:"Return at most N failed jobs (1–32).") in
  let before = Arg.(value & opt (some string) None & info ["before"] ~docv:"ID" ~doc:"Exclusive job ID from the prior page.") in
  local_read ~name:"queue:failed" ~doc:"Inspect retained failed jobs without payloads or row locks."
    Term.(const (failed registry) $ limit $ before $ Migration_cli.json)

let work slots max_jobs max_seconds json () =
  let execute () =
    let* () = local_environment () in
    let* limits = Queue_dispatch.limits ?slots ?max_jobs ?max_seconds ()
      |> Result.map_error (fun _ -> {exit_code=2; code="invalid_limits"; message="Invalid worker limits"}) in
    let* config = local_config worker in
    with_local_pool ~config ~on_error:(fun () -> fail 4 "indeterminate" "Worker outcome is indeterminate")
      (fun env pool ->
        match Demo_application_jobs.worker ~pool with
        | Error _ -> fail 2 "invalid_job_registry" "Invalid job registry"
        | Ok worker ->
            let summary = Queue_dispatch.with_signals (fun stop ->
              Queue_dispatch.run ~clock:(Eio.Stdenv.mono_clock env) ~stop limits worker) in
            let stop = match summary.stop_reason with
              | Job_limit -> "job_limit" | Time_limit -> "time_limit" | Requested -> "requested"
              | Database_error -> "database_error" | Repair_required -> "repair_required"
              | Indeterminate -> "indeterminate"
              | Already_running -> "already_running"
              | Handler_failures -> "handler_failures" in
            Ok (`Assoc ["selected", `Int summary.selected; "succeeded", `Int summary.succeeded;
                        "rejected", `Int summary.rejected; "released", `Int summary.released;
                        "terminalized", `Int summary.terminalized; "lost", `Int summary.lost;
                        "unknown", `Int summary.unknown; "errors", `Int summary.errors;
                        "failed", `Int summary.failed; "stop", `String stop])) in
  emit ~json "queue:work" (execute ())

let work_command =
  let option name doc = Arg.(value & opt (some int) None & info [name] ~docv:"N" ~doc) in
  let slots = option "slots" "Concurrent handler slots, from 1 to 4 (default 2)." in
  let jobs = option "max-jobs" "Maximum selected jobs, from 1 to 1000 (default 100)." in
  let seconds = option "max-seconds" "Run duration in seconds, from 1 to 3600 (default 60)." in
  local_write ~name:"queue:work" ~doc:"Run the bounded local job worker and report confirmed outcomes."
    Term.(const work $ slots $ jobs $ seconds $ Migration_cli.json)

module Retry = Demo_work_retry
type retry_operation = Retry | Retry_status | Forget_retry
let retry_name = function
  | Retry -> "queue:retry"
  | Retry_status -> "queue:retry-status"
  | Forget_retry -> "queue:forget-retry"

let lineage status source target = Ok (`Assoc [
  "status",`String status; "source_job_id",`String (Int64.to_string source);
  "target_job_id",`String (Int64.to_string target)])

let retry_result : Retry.result_state -> _ = function
  | Recorded {source_job_id;target_job_id} -> lineage "recorded" source_job_id target_job_id
  | Forgotten {source_job_id;target_job_id} -> lineage "forgotten" source_job_id target_job_id
  | Not_observed -> Ok (`Assoc ["status",`String "not_observed"])
  | Not_eligible -> fail 4 "not_eligible" "The retained job is not eligible for retry"
  | Not_retired -> fail 4 "not_retired" "Retry evidence is still inside its retention boundary"
  | Conflict -> fail 4 "conflict" "Retry identifiers belong to a different intent"
  | Full -> fail 4 "full" "Queue capacity reached"
  | Lineage_full -> fail 4 "lineage_full" "Retry evidence capacity reached"
  | Indeterminate -> fail 4 "indeterminate" "Retry evidence is indeterminate"
  | Commit_unknown -> fail 4 "commit_unknown" "Commit outcome unknown. Inspect retry status before further action."
  | Unavailable -> fail 4 "unavailable" "Queue retry service unavailable"

let retry_operation operation registry source operation_id json () =
  let execute () =
    let* () = local_environment () in
    let* request = match Retry.request ~source_job_id:source ~operation_id with
      | Some request -> Ok request
      | None -> fail 2 "invalid_input" "Use a positive job ID and a 32-character lowercase hexadecimal operation ID" in
    let* config = local_config (match operation with Forget_retry -> maintenance | Retry | Retry_status -> retry_binding) in
    with_local_pool ~config ~on_error:(fun () -> retry_result Unavailable)
      (fun _env pool -> retry_result (match operation with
        | Retry -> Retry.retry ~pool registry request
        | Retry_status -> Retry.status ~pool request
        | Forget_retry -> Retry.forget ~pool request)) in
  emit ~json (retry_name operation) (execute ())

let retry_commands registry =
  let required name doc = Arg.(required & opt (some string) None & info [name] ~docv:"ID" ~doc) in
  let source = required "job-id" "Positive original failed job ID." in
  let operation_id = required "operation-id" "Exact 32-character lowercase hexadecimal retry operation ID." in
  (* Only local database reads and writes are registered here. *)
  let command operation ~doc ~(effect_kind : [`Database_write | `Database_read]) =
    let name = retry_name operation in
    let term = Term.(const (retry_operation operation registry) $ source $ operation_id $ Migration_cli.json) in
    match effect_kind with
    | `Database_write -> local_write ~name ~doc term
    | `Database_read -> local_read ~name ~doc term in
  [command Retry ~doc:"Submit one new eligible retry with durable lineage." ~effect_kind:`Database_write;
   command Retry_status ~doc:"Read retained retry lineage by its exact identifiers." ~effect_kind:`Database_read;
   command Forget_retry ~doc:"Forget one retired retry record under the maintenance role." ~effect_kind:`Database_write]

let commands registry =
  let required_value option_name label doc =
    Arg.(required & opt (some string) None & info [option_name] ~docv:label ~doc) in
  let key = required_value "operation-id" "ID" "Stable 32-character lowercase hexadecimal identifier." in
  let mode = required_value "mode" "MODE" "Original operation mode (summary or count)." in
  let delay = Arg.(value & opt int64 0L & info ["delay-ms"] ~docv:"MS"
    ~doc:"Original delay in milliseconds, from 0 through 2678400000.") in
  (* Only local database reads and writes are registered here. *)
  let command operation ~doc ~(effect_kind : [`Database_write | `Database_read]) ~locking =
    let term = Term.(const (run operation registry) $ key $ mode $ delay $ Migration_cli.json) in
    match effect_kind with
    | `Database_write -> local_write ~name:(name operation) ~doc term
    | `Database_read -> local_read ~locking ~name:(name operation) ~doc term in
  [failed_command registry; prune_command; work_command;
   command Submit ~doc:"Submit one local work item and its job atomically." ~effect_kind:`Database_write ~locking:Unspecified;
   command Status ~doc:"Observe the original submission, job and receipt under row locks."
     ~effect_kind:`Database_read ~locking:Submission_observation] @ retry_commands registry
