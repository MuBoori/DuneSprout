open Framework_db
module D = Queue_declaration
module B = Queue_bootstrap
module P = Queue_producer
module K = Queue_worker
module U = Postgres.Unit_of_work
module L = Queue_lifecycle
module M = Framework_migrate.Migration

let ( let* ) = Result.bind
let get = function Ok x -> x | Error _ -> failwith "unexpected fixture error"

let job version =
  let scope value = get (D.Uniqueness_scope.make value) in
  let codec = get (D.Codec.enum ~equal:(=) [`Count,"count"; `Summary,"summary"; `Other,"other"]) in
  get (D.declare_unique_job ~name:"fixture.unique" ~version ~codec
    ~scope:(function `Count | `Summary -> scope "owner-a" | `Other -> scope "owner-b"))
let value = function "count" -> `Count | "summary" -> `Summary | "other" -> `Other | _ -> exit 2
let operation value = get (P.operation_id value)

let result = function
  | P.Committed {phase=L.Waiting; _} -> "waiting"
  | P.Committed {phase=L.Leased _; _} -> "leased"
  | P.Committed {phase=L.Terminal L.Succeeded; receipt_present=true} -> "succeeded"
  | P.Committed {phase=L.Terminal L.Rejected; receipt_present=false} -> "rejected"
  | P.Committed {phase=L.Terminal L.Exhausted; receipt_present=false} -> "exhausted"
  | P.Not_observed -> "not_observed"
  | P.Conflict -> "conflict"
  | P.Indeterminate -> "indeterminate"
  | P.Unavailable -> "unavailable"
  | _ -> failwith "unexpected submission disposition"

let db_result = function
  | Ok _ -> "committed"
  | Error Error.Conflict -> "conflict"
  | Error Error.Rollback_only -> "rollback"
  | Error _ -> "error"

let run pool version action args =
  let job = job version in
  let handler = B.bind job (fun context _ -> if B.record_receipt context then B.Done else B.Retry) in
  let registry = get (B.registry [B.Declare job] [handler]) in
  let submit () = get (P.bind ~pool registry job Work_item_repository.adapter) in
  let admission producer operation = U.run (Postgres.unit_of_work pool) (fun work ->
    P.with_admission producer ~work (operation ~work)) in
  match action,args with
  | "submit",[key;payload;delay] ->
      (match P.submit_with_uniqueness (submit ()) ~operation_id:key (value payload) ~delay_ms:(Int64.of_string delay) with
       | P.Active_duplicate -> "duplicate"
       | P.Submission outcome -> result outcome)
  | "status",[key;payload;delay] ->
      result (P.status (submit ()) ~operation_id:key (value payload) ~delay_ms:(Int64.of_string delay))
  | "rollback",[key;payload] ->
      let producer = submit () in
      db_result (admission producer (fun ~work token ->
        let* _ = P.enqueue producer token ~work (operation key) ~delay:(get (P.delay 0L)) (value payload) in
        Error Error.Rollback_only))
  | "retry",[id;source;replacement] ->
      let producer = submit () in
      db_result (admission producer (fun ~work token ->
        P.retry_exhausted producer token ~work ~source_job_id:(Int64.of_string id)
          ~source_operation:(operation source) ~replacement:(operation replacement)))
  | ("lease" | "release" | "reject" | "reject-error" | "work" | "stale"),[] ->
      let worker = get (K.create ~pool registry [K.Register (job, Demo_work_effect.prepare)]) in
      (match get (K.claim_one worker ~name:(D.name job) ~version) with
       | K.Empty -> "empty"
       | K.Terminalized -> "terminalized"
       | K.Repair_required -> "repair_required"
       | K.Acquired lease ->
           let owned = function K.Current -> "current" | K.Lost -> "lost" in
           match action with
           | "lease" -> K.abandon lease; "leased"
           | "release" -> owned (get (K.release lease))
           | "reject" -> owned (get (K.settle lease `Rejected))
           | "reject-error" -> db_result (K.settle lease `Rejected)
           | "work" ->
               (match get (K.perform lease) with
                | K.Handled B.Done -> owned (get (K.settle lease `Succeeded))
                | _ -> failwith "unexpected handler disposition")
           | "stale" ->
               print_endline "leased";
               let () = match read_line () with "release" -> () | _ -> exit 2 in
               owned (get (K.release lease))
           | _ -> assert false)
  | _ -> exit 2

let () = Eio_main.run @@ fun env ->
  let stdenv = (env :> Caqti_eio.stdenv) in
  match Array.to_list Sys.argv with
  | [_;"migrate"] ->
      let config = get (Postgres.Config.migration ~uri:(Sys.getenv "FRAMEWORK_TEST_MIGRATION_URI") ()) in
      let installation = M.create ~version:"20261205000001" ~name:"install_job_uniqueness"
        ~up:Queue_storage.Unique.install ~down:None in
      let manifest = M.manifest [
        M20261204020000_create_queue_storage.migration;
        M20261204020001_create_work_items.migration;
        M20261204060000_create_work_retries.migration;
        installation;
      ] in
      ignore (get (Framework_migrate.Migrator.up ~stdenv config manifest))
  | _::action::version::args ->
      let config = get (Postgres.Config.runtime ~statement_timeout_ms:12000 ~lock_timeout_ms:10000 ~uri:(Sys.getenv "FRAMEWORK_TEST_UNIQUE_URI") ()) in
      print_endline (get (Postgres.with_pool ~stdenv config (fun pool ->
        Ok (run pool (int_of_string version) action args))))
  | _ -> exit 2
