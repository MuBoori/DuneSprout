open Framework_db
module D = Queue_declaration
module B = Queue_bootstrap
module W = Queue_worker
module M = Queue_maintenance
let ( let* ) = Result.bind
let get = function Ok value -> value | Error _ -> failwith "unexpected assembly error"

let reports = Demo_report_effects.registrations
let entries = Notice_effects.registrations @ reports
let linked = List.map (fun (W.Register (job,_)) -> B.Declare job) entries
let registry = get (B.registry linked (Notice_effects.bindings @ Demo_report_effects.bindings))
let resolve ~name ~version = match Notice_effects.resolve ~name ~version with
  | Some _ as result -> result | None -> Demo_report_effects.resolve ~name ~version

let work worker job action =
  let* result = W.claim_one worker ~name:(D.name job) ~version:(D.version job) in
  match result with
  | Empty -> Ok "empty" | Repair_required -> Ok "repair" | Terminalized -> Ok "terminal"
  | Acquired lease ->
      if action = "wait" then (print_endline "claimed"; ignore (read_line ()));
      let* result = W.perform lease in
      match result with
      | Ownership_lost -> Ok "lost"
      | Handled B.Done ->
          if action = "hold" then (print_endline "effect"; ignore (read_line ()));
          let* current = W.settle lease `Succeeded in
          Ok (match current with Current -> "done" | Lost -> "lost")
      | Handled (B.Retry | Reject) -> Ok "refused"

let () = Eio_main.run @@ fun env ->
  let action = Sys.argv.(1) in
  let pruning = action = "prune" || action = "legacy" in
  let role = if pruning then "framework_maintenance" else "framework_worker" in
  let uri = Sys.getenv "FRAMEWORK_TEST_NOTICE_WORK_URI" in
  ignore (get (Postgres.Config.local_runtime ~user:role ~uri ()));
  let config = get (Postgres.Config.runtime ~uri ~lock_timeout_ms:6000 ~statement_timeout_ms:8000 ()) in
  let result = Postgres.with_pool ~stdenv:(env :> Caqti_eio.stdenv) config (fun pool ->
    if pruning then
      let resolve = if action = "legacy" then Demo_report_effects.resolve else resolve in
      let report = M.prune_registered ~pool ~resolve ~limit:8 in
      let stop = match report.stop with M.Empty -> "empty" | Limit -> "limit"
        | Retention_blocked -> "blocked" | Repair_required -> "repair" | Indeterminate -> "unknown"
        | Unavailable -> "unavailable" | Invalid_limit -> "invalid" in
      Ok (Printf.sprintf "%d %s" report.pruned stop)
    else
      let worker = get (W.create ~pool registry entries) in
      match action with
      | "index" -> work worker Demo_report_plan.index_job action
      | "audit" -> work worker Demo_report_plan.audit_job action
      | "work" | "hold" | "wait" -> work worker Notice_plan.job action
      | _ -> failwith "unsupported fixture operation") in
  print_endline (match result with Ok s -> s | Error Error.Invalid_data -> "mismatch"
    | Error Error.Commit_unknown -> "unknown" | Error _ -> "unavailable")
