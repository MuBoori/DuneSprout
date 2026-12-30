open Framework_db
module D = Queue_declaration
module B = Queue_bootstrap
module P = Queue_producer
module C = P.Chain
module K = Queue_worker
module L = Queue_lifecycle
module M = Framework_migrate.Migration

let ( let* ) = Result.bind
let get = function Ok x -> x | Error _ -> failwith "unexpected chain fixture error"

let jobs =
  let codec = get (D.Codec.enum [true,"count"; false,"summary"] ~equal:Bool.equal) in
  List.map (fun name -> get (D.declare_chain_job ~name:("chain_fixture." ^ name) ~version:2 ~codec))
    ["first"; "second"; "third"]
let callback name =
  get (D.declare_chain_job ~name:("chain_fixture." ^ name) ~version:2
    ~codec:(D.codec (List.hd jobs)))
let on_success = callback "success" and on_failure = callback "failure"
let widest =
  let codec = get (D.Codec.enum [true,String.make 32 ':'] ~equal:Bool.equal) in
  get (D.declare_chain_job ~name:(String.make 64 'x') ~version:65535 ~codec)
let registered_jobs = jobs @ [on_success;on_failure;widest]
let ordinary =
  get (D.declare ~name:"chain_fixture.first" ~version:1 ~codec:(D.codec (List.hd jobs)))
let bind job = B.bind job (fun context _ -> if B.record_receipt context then B.Done else B.Retry)
let registry = get (B.registry (List.map (fun job -> B.Declare job) registered_jobs) (List.map bind registered_jobs))
let ordinary_registry = get (B.registry [B.Declare ordinary] [bind ordinary])
let ordinary_key = String.make 32 'a'
let plan values = get (C.plan registry (List.map2 (fun job value -> C.Step (job,value)) jobs values))
let legacy_adapter =
  let adapter = Work_item_repository.adapter in
  let admitted operation_id = match D.Chain_key.read operation_id with
    | Some (_,slot) -> slot < D.Chain_key.max_steps
    | None -> false in
  {P.lookup=(fun access ~operation_id ->
     if admitted operation_id then adapter.lookup access ~operation_id else Error Error.Invalid_data);
   record=(fun access ~operation_id ~job_id ~encoded_mode ~delay_ms ->
     if admitted operation_id then adapter.record access ~operation_id ~job_id ~encoded_mode ~delay_ms
     else Error Error.Invalid_data)}

let phase = function
  | C.Dormant -> "dormant" | C.Waiting -> "waiting" | C.Leased -> "leased"
  | C.Succeeded -> "succeeded" | C.Failed L.Rejected -> "rejected"
  | C.Failed L.Exhausted -> "exhausted" | C.Failed (L.Quarantined _) -> "quarantined"
  | C.Failed L.Succeeded -> "invalid" | C.Stopped -> "stopped"
  | C.Pruned {receipt_present=true} -> "pruned_receipt"
  | C.Pruned {receipt_present=false} -> "pruned"

let outcome = function
  | C.Not_observed -> "not_observed"
  | C.Retired -> "retired"
  | C.Conflict -> "conflict"
  | C.Full -> "full"
  | C.Commit_unknown -> "commit_unknown"
  | C.Indeterminate -> "indeterminate"
  | C.Unavailable -> "unavailable"
  | C.Observed phases -> String.concat "," (List.map phase phases)

let callback_plan mode =
  if mode = "max" then
    let step = C.Step (widest,true) in
    get (C.plan_with_callbacks registry ~on_success:step ~on_failure:step
      (List.init D.Chain_key.max_steps (fun _ -> step)))
  else
    let steps = List.map2 (fun job value -> C.Step (job,value)) jobs [true;false;true] in
    let success = C.Step (on_success,mode <> "different") and failure = C.Step (on_failure,false) in
    get (C.plan_with_callbacks registry
      ?on_success:(if mode = "failure" then None else Some success)
      ?on_failure:(if mode = "success" then None else Some failure) steps)

let callback_view (seen : C.observation) =
  let render = Option.fold ~none:"absent" ~some:phase in
  String.concat "|" [outcome seen.chain;render seen.on_success;render seen.on_failure]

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

let trace_worker pool action name =
  let module Trace = Framework_core.Trace_id in
  let bind job = B.bind job (fun context _ ->
    print_endline (Option.fold ~none:"untraced" ~some:Trace.to_string (B.trace context));
    match action with
    | "retry" -> B.Retry
    | "reject" -> B.Reject
    | "done" when B.record_receipt context -> B.Done
    | _ -> failwith "unexpected traced handler outcome") in
  let registry = get (B.registry (List.map (fun job -> B.Declare job) registered_jobs)
                       (List.map bind registered_jobs)) in
  let worker = get (K.create_traced ~pool registry
    (List.map (fun job -> K.Register (job,Demo_work_effect.prepare)) registered_jobs)) in
  match get (K.claim_one worker ~name:("chain_fixture." ^ name) ~version:2) with
  | K.Empty -> "empty"
  | K.Acquired lease ->
      (match get (K.perform lease) with
       | K.Handled B.Done -> settled (K.settle lease `Succeeded)
       | K.Handled B.Reject -> settled (K.settle lease `Rejected)
       | K.Handled B.Retry -> settled (K.release lease)
       | _ -> failwith "unexpected traced worker outcome")
  | _ -> failwith "traced job was not acquired"

let run pool = function
  | ["trace-worker";action;name] -> trace_worker pool action name
  | [action;key;mode;trace_text] ->
      let trace = Option.get (Framework_core.Trace_id.Adapter.of_storage trace_text) in
      let id = get (D.Chain_key.id key) and plan = callback_plan mode in
      let adapter = Work_item_repository.adapter in
      let module U = Postgres.Unit_of_work in
      (match action with
       | "facade" when mode = "both" ->
           let module S = Queue_chain_submission in
           (match jobs with
            | [first;second;third] ->
                (match Chain_example.publish ~trace (C.submitter ~pool ~adapter registry) id
                    ~first ~value:true ~following:[S.step second false;S.step third true]
                    ~on_success:(S.step on_success true) ~on_failure:(S.step on_failure false) () with
                 | S.Observed -> "observed" | S.Commit_unknown -> "commit_unknown"
                 | S.Unavailable -> "unavailable" | _ -> "unexpected")
            | _ -> failwith "three ordered declarations required")
       | "trace-submit" -> outcome (C.submit_traced ~trace ~pool ~adapter id plan)
       | "trace-enqueue" | "trace-rollback" ->
           (match U.run (Postgres.unit_of_work pool) (fun work ->
              let* ids = C.enqueue_traced ~trace ~pool ~work ~adapter id plan in
              if action = "trace-rollback" then Error Error.Rollback_only else Ok (List.length ids)) with
            | Ok count -> string_of_int count
            | Error Error.Rollback_only -> "rollback"
            | Error Error.Conflict -> "conflict"
            | Error _ -> "error")
       | _ -> exit 2)
  | ["ordinary-submit"] ->
      let producer = get (P.bind ~pool ordinary_registry ordinary Work_item_repository.adapter) in
      (match P.submit producer ~operation_id:ordinary_key true ~delay_ms:0L with
       | P.Committed {phase=L.Waiting;receipt_present=false} -> "waiting"
       | _ -> failwith "ordinary job admission failed")
  | ["ordinary-work"] ->
      let worker = get (K.create ~pool ordinary_registry [K.Register (ordinary,Demo_work_effect.prepare)]) in
      (match get (K.claim_one worker ~name:(D.name ordinary) ~version:(D.version ordinary)) with
       | K.Acquired lease ->
           (match get (K.perform lease) with
            | K.Handled B.Done -> settled (K.settle lease `Succeeded)
            | _ -> failwith "ordinary business receipt failed")
       | _ -> failwith "ordinary claim failed")
  | ["submit"; id] | ["conflict"; id] as args ->
      let values = match args with ["submit"; _] -> [true;false;true] | _ -> [false;false;true] in
      outcome (C.submit ~pool ~adapter:legacy_adapter (get (D.Chain_key.id id)) (plan values))
  | ["cancel"; id] | ["cancel-conflict"; id] as args ->
      let values = match args with ["cancel"; _] -> [true;false;true] | _ -> [false;false;true] in
      let authority = C.cancellation ~pool ~lookup:legacy_adapter.lookup in
      (match C.cancel authority (get (D.Chain_key.id id)) (plan values) with
       | C.Cancelled -> "cancelled" | C.In_flight -> "in_flight" | C.Receipt_present -> "receipt_present"
       | C.Unchanged result -> outcome result)
  | ["status"; id] ->
      outcome (C.status ~pool ~adapter:legacy_adapter (get (D.Chain_key.id id)) (plan [true;false;true]))
  | ["rollback"; id] ->
      let module U = Postgres.Unit_of_work in
      (match U.run (Postgres.unit_of_work pool) (fun work ->
        let* _ = C.enqueue ~pool ~work ~adapter:legacy_adapter
          (get (D.Chain_key.id id)) (plan [true;false;true]) in
        Error Error.Rollback_only) with
       | Error Error.Rollback_only -> "rollback"
       | _ -> failwith "expected enclosing rollback")
  | [action;id;mode] ->
      let id = get (D.Chain_key.id id) and plan = callback_plan mode in
      let adapter = Work_item_repository.adapter in
      (match action with
       | "submit-callbacks" -> outcome (C.submit ~pool ~adapter id plan)
       | "status-callbacks" -> callback_view (C.status_with_callbacks ~pool ~adapter id plan)
       | "cancel-callbacks" ->
           let authority = C.cancellation ~pool ~lookup:adapter.lookup in
           (match C.cancel authority id plan with
            | C.Cancelled -> "cancelled" | C.In_flight -> "in_flight" | C.Receipt_present -> "receipt_present"
            | C.Unchanged result -> outcome result)
       | "rollback-callbacks" ->
           let module U = Postgres.Unit_of_work in
           (match U.run (Postgres.unit_of_work pool) (fun work ->
             let* _ = C.enqueue ~pool ~work ~adapter id plan in Error Error.Rollback_only) with
            | Error Error.Rollback_only -> "rollback"
            | _ -> failwith "expected enclosing rollback")
       | _ -> exit 2)
  | ["prune"] ->
      let module Maintenance = Queue_maintenance in
      let resolve ~name ~version =
        List.find_map (fun job ->
          if D.name job = name && Int64.of_int (D.version job) = version
          then Some (Maintenance.Register (job,mark_pruned)) else None) (ordinary::registered_jobs) in
      let report = Maintenance.prune_registered ~pool ~resolve ~limit:8 in
      string_of_int report.pruned
  | ["probe-legacy-reader";id] ->
      let module U = Postgres.Unit_of_work in
      let result = U.run (Postgres.unit_of_work pool) (fun work ->
        Postgres.Work.with_access ~pool work (fun access ->
          Queue_storage.Chain.find access ~job:(Int64.of_string id))) in
      (match result with
       | Ok member -> string_of_int member.length
       | Error Error.Invalid_data -> "unsupported_layout"
       | Error _ -> failwith "unexpected legacy layout result")
  | [action; name] ->
      let worker = get (K.create ~pool registry
        (List.map (fun job -> K.Register (job,Demo_work_effect.prepare)) registered_jobs)) in
      (match get (K.claim_one worker ~name:("chain_fixture." ^ name) ~version:2) with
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
           | "lease" -> K.abandon lease; "leased"
           | "reject" -> settled (K.settle lease `Rejected)
           | "work" -> perform (); settled (K.settle lease `Succeeded)
           | "park-release-receipt" -> perform (); gate "receipted"; settled (K.release lease)
           | "park-reject" -> gate "leased"; settled (K.settle lease `Rejected)
           | "release" -> settled (K.release lease)
           | "park-settlement" -> perform (); gate "receipted"; settled (K.settle lease `Succeeded)
           | _ -> exit 2)
  | _ -> exit 2

let () = Eio_main.run @@ fun env ->
  let stdenv = (env :> Caqti_eio.stdenv) in
  match List.tl (Array.to_list Sys.argv) with
  | ["migrate"] | ["migrate-base"] | ["migrate-callbacks"] | ["migrate-traces"] as command ->
      let config = get (Postgres.Config.migration ~uri:(Sys.getenv "FRAMEWORK_TEST_MIGRATION_URI") ()) in
      let chain = M.create ~version:"20261205000002" ~name:"install_job_chains"
        ~up:Queue_storage.Chain.install ~down:None in
      let base = [M20261204020000_create_queue_storage.migration;
                  M20261204020001_create_work_items.migration] in
      let callbacks = M.create ~version:"20261205000004" ~name:"expand_job_chain_callbacks"
        ~up:Queue_storage.Chain.callbacks_install ~down:None in
      let traces = M.create ~version:"20261205000005" ~name:"install_job_trace"
        ~up:Queue_storage.Trace.install ~down:None in
      let entries = match command with
        | ["migrate"] -> base @ [chain]
        | ["migrate-callbacks"] -> base @ [chain;callbacks]
        | ["migrate-traces"] -> base @ [chain;callbacks;traces]
        | _ -> base in
      ignore (get (Framework_migrate.Migrator.up ~stdenv config (M.manifest entries)))
  | args ->
      let config = get (Postgres.Config.runtime ~statement_timeout_ms:12000 ~lock_timeout_ms:10000 ~uri:(Sys.getenv "FRAMEWORK_TEST_CHAIN_URI") ()) in
      print_endline (get (Postgres.with_pool ~stdenv config (fun pool -> Ok (run pool args))))
