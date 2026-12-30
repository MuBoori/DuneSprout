open Framework_db
module P = Demo_report_plan
module A = Demo_report_effects
module D = Queue_declaration
module B = Queue_bootstrap
module W = Queue_worker
module M = Queue_maintenance
let get = function Ok value -> value | Error _ -> failwith "fixture configuration"
let ( let* ) = Result.bind
let work worker job action =
  let* poll = W.claim_one worker ~name:(D.name job) ~version:(D.version job) in
  match poll with
  | W.Empty -> Ok "EMPTY" | Terminalized -> Ok "TERMINAL" | Repair_required -> Ok "REPAIR"
  | Acquired lease ->
      if action = "claim" then Ok "CLAIM" else
      let* result = W.perform lease in
      match result with
      | W.Ownership_lost -> Ok "LOST"
      | Handled B.Retry when action = "trace-retry" ->
          let* result = W.release lease in
          (match result with Current -> Ok "RETRY" | Lost -> Ok "LOST")
      | Handled B.Done when action = "hold" ->
          print_endline "EFFECT"; Eio.Fiber.await_cancel ()
      | Handled B.Done ->
          let* result = W.settle lease `Succeeded in
          (match result with Current -> Ok "DONE" | Lost -> Ok "LOST")
      | Handled (B.Retry | Reject) -> Ok "REFUSED"

let () = Eio_main.run (fun env ->
  if Sys.getenv "FRAMEWORK_ENV" <> "test" then failwith "owned cluster required";
  let action = Sys.argv.(1) in
  let pruning = action = "prune" || action = "blocked" in
  let role = if pruning then "framework_maintenance" else "framework_worker" in
  let uri = Uri.make ~scheme:"postgresql" ~host:"" ~path:"/"
    ~query:["host",[Sys.getenv "FRAMEWORK_TEST_SOCKET"];"user",[role];"dbname",["framework_test"]] () in
  let cfg = get (Postgres.Config.local_runtime ~user:role ~uri:(Uri.to_string uri) ()) in
  let result = Postgres.with_pool ~stdenv:(env :> Caqti_eio.stdenv) cfg (fun pool ->
    if pruning then (
      let resolve = if action = "blocked" then (fun ~name:_ ~version:_ -> None) else A.resolve in
      let report = M.prune_registered ~pool ~resolve ~limit:2 in
      let code = match report.stop with M.Empty -> "EMPTY" | Limit -> "LIMIT"
        | Retention_blocked -> "BLOCKED" | Repair_required -> "REPAIR"
        | Indeterminate -> "UNKNOWN" | Unavailable -> "DB" | Invalid_limit -> "INVALID" in
      Ok (Printf.sprintf "%d %s" report.pruned code))
    else if action = "dispatch-raise" then (
      (* An ordinary listener exception is contained to its delivery. The
         message is a sentinel that must not reach any output. *)
      let attempts = ref [] in
      let binding job raising =
        B.bind job (fun context mode ->
          attempts := (D.name job, mode) :: !attempts;
          if raising && mode = P.Summary then failwith "listener-handler-sentinel-51c9"
          else if B.record_receipt context then B.Done else B.Retry) in
      let registry = get (B.registry
        [B.Declare P.index_job; B.Declare P.audit_job]
        [binding P.index_job false; binding P.audit_job true]) in
      let worker = get (W.create ~pool registry A.registrations) in
      let module Dispatch = Queue_dispatch in
      let stop, _ = Eio.Promise.create () in
      let limits = get (Dispatch.limits ~slots:1 ~max_jobs:4 ~max_seconds:10 ()) in
      let outcome = Dispatch.run ~clock:(Eio.Stdenv.mono_clock env) ~stop limits worker in
      if outcome.stop_reason <> Dispatch.Job_limit || outcome.selected <> 4 || outcome.failed <> 1 ||
         outcome.succeeded <> 3 || outcome.released <> 0 || outcome.rejected <> 0 ||
         outcome.errors <> 0 || outcome.unknown <> 0 || outcome.lost <> 0 ||
         outcome.terminalized <> 0 then failwith "unexpected event dispatch summary";
      let audit = D.name P.audit_job and index = D.name P.index_job in
      if List.rev !attempts <> [audit,P.Summary; index,P.Summary; audit,P.Count; index,P.Count]
      then failwith "unrelated event was not dispatched after the contained failure";
      Ok "CONTAINED 1 SETTLED 3")
    else if action = "dispatch-retry" then (
      let attempts = ref [] in
      let binding job retry =
        B.bind job (fun context mode ->
          attempts := (D.name job, mode) :: !attempts;
          if retry && mode = P.Summary then B.Retry
          else if B.record_receipt context then B.Done else B.Retry) in
      let registry = get (B.registry
        [B.Declare P.index_job; B.Declare P.audit_job]
        [binding P.index_job false; binding P.audit_job true]) in
      let worker = get (W.create ~pool registry A.registrations) in
      let module Dispatch = Queue_dispatch in
      let stop, _ = Eio.Promise.create () in
      let limits = get (Dispatch.limits ~slots:1 ~max_jobs:4 ~max_seconds:10 ()) in
      let outcome = Dispatch.run ~clock:(Eio.Stdenv.mono_clock env) ~stop limits worker in
      if outcome.stop_reason <> Dispatch.Job_limit || outcome.selected <> 4 ||
         outcome.succeeded <> 3 || outcome.released <> 1 || outcome.rejected <> 0 || outcome.failed <> 0 ||
         outcome.errors <> 0 || outcome.unknown <> 0 || outcome.lost <> 0 ||
         outcome.terminalized <> 0 then failwith "unexpected event dispatch summary";
      let audit = D.name P.audit_job and index = D.name P.index_job in
      if List.rev !attempts <> [audit,P.Summary; index,P.Summary; audit,P.Count; index,P.Count]
      then failwith "unrelated event was not dispatched after the known retry";
      Ok "RELEASED 1 SETTLED 3")
    else
      let tracing = action = "trace-work" || action = "trace-retry" in
      let run service =
        let bindings = if tracing then
            let trace_handler context _ =
              let module Http = Framework_http.Http in
              if Http.current_trace () <> None || Http.call_request (Option.get service) () <> Error Http.Closed
              then failwith "queued listener inherited its caller request";
              (match B.trace context with
               | None -> print_endline "UNTRACED"
               | Some trace ->
                   let label, value = Framework_core.Trace_id.log_field trace in
                   Printf.printf "%s=%s\n%!" label value);
              if action = "trace-retry" then B.Retry
              else if B.record_receipt context then B.Done else B.Retry in
            [B.bind P.index_job trace_handler; B.bind P.audit_job trace_handler]
          else A.bindings in
        let registry = get (B.registry [B.Declare P.index_job; B.Declare P.audit_job] bindings) in
        let create = if tracing then W.create_traced else W.create in
        let worker = get (create ~pool registry A.registrations) in
        let job = match Sys.argv.(2) with "index" -> P.index_job | "audit" -> P.audit_job
          | _ -> failwith "fixture listener" in
        work worker job action in
      if not tracing then run None else
      let module Scope = Framework_http_internal.Scope in
      let clock = Eio.Stdenv.mono_clock env in
      let trace = Option.get (Framework_core.Trace_id.Adapter.of_storage (String.make 32 'e')) in
      let expires = Option.get (Mtime.add_span (Eio.Time.Mono.now clock) Mtime.Span.min) in
      Scope.with_request ~clock ~expires ~trace (fun scope -> Scope.with_handler scope (fun () ->
        Scope.with_service scope Fun.id (fun service ->
          let result = run (Some service) in
          assert (Framework_http.Http.call_request service () = Ok ());
          result)))) in
  print_endline (match result with Ok message -> message | Error Error.Invalid_data -> "MISMATCH"
    | Error Error.Commit_unknown -> "UNKNOWN" | Error _ -> "DB"))
