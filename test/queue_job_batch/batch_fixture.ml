open Framework_db
module D = Queue_declaration
module B = Queue_bootstrap
module P = Queue_producer
module G = P.Job_batch
module K = Queue_worker
module M = Framework_migrate.Migration

let ( let* ) = Result.bind
let get = function Ok x -> x | Error _ -> failwith "unexpected batch fixture error"

let job name =
  let codec = get (D.Codec.enum [true,"count";false,"summary"] ~equal:Bool.equal) in
  get (D.declare_batch_job ~name:("batch_fixture." ^ name) ~version:1 ~codec)
let first = job "first" and second = job "second"
let on_success = job "success" and on_failure = job "failure"
let jobs = [first;second;on_success;on_failure]
let bind ?(print_origin=false) job = B.bind job (fun context _ ->
  if print_origin then print_endline (Option.fold ~none:"absent" ~some:Framework_core.Trace_id.to_string (B.trace context));
  if B.record_receipt context then B.Done else B.Retry)
let registry = get (B.registry (List.map (fun job -> B.Declare job) jobs) (List.map (fun job -> bind job) jobs))
let adapter = Work_item_repository.adapter
let plan mode =
  let members = [G.Step (first,mode <> "different");G.Step (second,false)] in
  let create = G.plan registry ~members in
  match mode with
  | "simple" -> get (create ())
  | "full" | "different" -> get (create ~on_success:(G.Step (on_success,true))
    ~on_failure:(G.Step (on_failure,false)) ())
  | _ -> exit 2

let progress (p : G.progress) =
  let callback = match p.callback with None -> "none" | Some G.Success -> "success" | Some G.Failure -> "failure" in
  Printf.sprintf "%d,%d,%d,%d,%s" p.pending p.succeeded p.failed p.cancelled callback

let outcome = function
  | G.Observed p -> progress p
  | G.Not_observed -> "not_observed"
  | G.Retired -> "retired"
  | G.Conflict -> "conflict"
  | G.Full -> "full"
  | G.Commit_unknown -> "commit_unknown"
  | G.Indeterminate -> "indeterminate"
  | G.Unavailable -> "unavailable"

let settled = function
  | Ok K.Current -> "current" | Ok K.Lost -> "lost"
  | Error Error.Commit_unknown -> "commit_unknown"
  | Error _ -> "error"

let mark_pruned access ~operation_id ~job_id ~phase:_ =
  let module T = Demo_work_tables.Item in
  let module Q = Query in
  let module S = Sql_type in
  let number = S.scalar (S.option S.int64) in
  let key = Queue_storage.Columns.operation_key in
  let descriptor = Q.update T.table ~params:(S.pair number (S.scalar key))
    [Q.set T.pruned_job_id (Q.left (Q.param (S.option S.int64)))]
    ~where:(Q.equal T.op_key (Q.right number (Q.param key))) in
  let* changed = Postgres.Work.exec access descriptor (Some job_id,operation_id) in
  if changed = 1 then Ok () else Error Error.Invalid_data

let run pool = function
  | [action;key;mode;origin] ->
      let id = get (D.Batch_key.id key) and plan = plan mode in
      let trace = Option.get (Framework_core.Trace_id.Adapter.of_storage origin) in
      (match action with
       | "facade" when mode = "full" ->
           let module S = Queue_batch_submission in
           (match Batch_example.request ~trace (G.submitter ~pool ~adapter registry) id
               ~first:(S.step first true) ~second:(S.step second false)
               ~success:(S.step on_success true) ~failure:(S.step on_failure false) with
            | S.Observed -> "observed" | S.Unavailable -> "unavailable" | _ -> "unexpected")
       | "trace-submit" -> outcome (G.submit_traced ~trace ~pool ~adapter id plan)
       | "trace-enqueue" | "trace-rollback" ->
           (match Postgres.Unit_of_work.run (Postgres.unit_of_work pool) (fun work ->
              let* value = G.enqueue_traced ~trace ~pool ~work ~adapter id plan in
              if action = "trace-rollback" then Error Error.Rollback_only else Ok value) with
            | Ok value -> progress value | Error Error.Rollback_only -> "rollback"
            | Error Error.Conflict -> "conflict" | Error _ -> "error")
       | _ -> exit 2)
  | [action; id; mode] ->
      let id = get (D.Batch_key.id id) and plan = plan mode in
      (match action with
       | "submit" -> outcome (G.submit ~pool ~adapter id plan)
       | "status" -> outcome (G.status ~pool ~lookup:adapter.lookup id plan)
       | "cancel" ->
           let authority = G.cancellation ~pool ~lookup:adapter.lookup in
           (match G.cancel authority id plan with
            | G.Cancelled view -> "cancelled:" ^ progress view
            | G.In_flight -> "in_flight" | G.Receipt_present -> "receipt_present"
            | G.Unchanged result -> outcome result)
       | "retire" ->
           let authority = G.retirement ~pool ~lookup:adapter.lookup in
           (match G.retire authority id plan with
            | G.Deleted -> "deleted" | G.Retention_pending -> "retention_pending"
            | G.Retire_unchanged result -> outcome result)
       | "rollback" ->
           let module U = Postgres.Unit_of_work in
           (match U.run (Postgres.unit_of_work pool) (fun work ->
             let* _ = G.enqueue ~pool ~work ~adapter id plan in Error Error.Rollback_only) with
            | Error Error.Rollback_only -> "rollback"
            | _ -> failwith "expected enclosing rollback")
       | _ -> exit 2)
  | ["prune"] ->
      let module Maintenance = Queue_maintenance in
      let resolve ~name ~version =
        List.find_map (fun job ->
          if D.name job = name && Int64.of_int (D.version job) = version
          then Some (Maintenance.Register (job,mark_pruned)) else None) jobs in
      let report = Maintenance.prune_registered ~pool ~resolve ~limit:32 in
      string_of_int report.pruned
  | [action; name] ->
      let print_origin = List.mem action ["observe";"observe-legacy"] in
      let registry = if not print_origin then registry else
        get (B.registry (List.map (fun job -> B.Declare job) jobs) (List.map (bind ~print_origin:true) jobs)) in
      let create = if action = "observe" then K.create_traced else K.create in
      let worker = get (create ~pool registry
        (List.map (fun job -> K.Register (job,Demo_work_effect.prepare)) jobs)) in
      (match get (K.claim_one worker ~name:("batch_fixture." ^ name) ~version:1) with
       | K.Empty -> "empty"
       | K.Repair_required -> "repair_required"
       | K.Terminalized -> "terminalized"
       | K.Acquired lease ->
           let gate label =
             print_endline label;
             if read_line () <> "continue" then failwith "unexpected fixture command" in
           let perform () = match get (K.perform lease) with
             | K.Handled B.Done -> ()
             | _ -> failwith "expected checked business receipt" in
           match action with
           | "reject" -> settled (K.settle lease `Rejected)
           | "work" | "observe" | "observe-legacy" -> perform (); settled (K.settle lease `Succeeded)
           | "park-settlement" -> perform (); gate "receipted"; settled (K.settle lease `Succeeded)
           | "park-release" -> perform (); gate "receipted"; settled (K.release lease)
           | _ -> exit 2)
  | _ -> exit 2

let () = Eio_main.run @@ fun env ->
  let stdenv = (env :> Caqti_eio.stdenv) in
  match List.tl (Array.to_list Sys.argv) with
  | (["migrate"] | ["migrate-traces"]) as command ->
      let config = get (Postgres.Config.migration ~uri:(Sys.getenv "FRAMEWORK_TEST_MIGRATION_URI") ()) in
      let batch = M.create ~version:"20261205000003" ~name:"install_job_batches"
        ~up:Queue_storage.Job_batch.install ~down:None in
      let traces = if command = ["migrate-traces"] then
        [M.create ~version:"20261205000004" ~name:"install_job_trace" ~up:Queue_storage.Trace.install ~down:None]
        else [] in
      ignore (get (Framework_migrate.Migrator.up ~stdenv config
        (M.manifest ([M20261204020000_create_queue_storage.migration;
                     M20261204020001_create_work_items.migration;batch] @ traces))))
  | args ->
      let config = get (Postgres.Config.runtime ~statement_timeout_ms:12000 ~lock_timeout_ms:10000 ~uri:(Sys.getenv "FRAMEWORK_TEST_BATCH_URI") ()) in
      print_endline (get (Postgres.with_pool ~stdenv config (fun pool -> Ok (run pool args))))
