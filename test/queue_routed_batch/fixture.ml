open Framework_db
module D = Queue_declaration
module B = Queue_bootstrap
module G = Queue_producer.Job_batch
module R = G.Routed
module K = Queue_worker
module M = Framework_migrate.Migration
let ( let* ) = Result.bind
let get = function Ok value -> value | Error _ -> failwith "routed batch fixture"
let queue name = get (D.Queue.make name)
let normal = D.Queue.default
let high = queue "priority"
let low = queue "bulk"
let codec = get (D.Codec.enum [true,"count";false,"summary"] ~equal:Bool.equal)
let job name ~version default allow = get
  (D.declare_routed_batch_job ~name:("fixture." ^ name) ~version ~codec ~default ~allow)
let first = job "first" ~version:65535 high [normal]
let second = job "second" ~version:1 normal [low]
let success = job "success" ~version:1 normal [high]
let failure = job "failure" ~version:1 normal [low]
let jobs = [first;second;success;failure]
let standalone = get (D.declare_routed_job ~name:(D.name first) ~version:(D.version first)
  ~default:normal ~allow:[high] ~codec ())
let register jobs bind = get (B.registry (List.map (fun job -> B.Declare job) jobs) (List.map bind jobs))
let registry = register jobs (fun job -> B.bind job (fun _ _ -> failwith "declaration-only fixture"))
let chain = get (D.declare_routed_chain_job ~name:(D.name second) ~version:(D.version second)
  ~default:normal ~allow:[low] ~codec)
let budgets first second =
  let group = get (K.Budget.group ~slot:1 ~name:"fixture.group" ~max_leases:1 [B.Declare first;B.Declare second]) in
  get (K.Budget.catalog [group])

let plan mode =
  let destination = if mode = "alternate" then normal else low in
  get (R.plan registry ~default:normal
    ~members:[R.step first true; R.step ~destination second (mode <> "fail")]
    ~on_success:(R.step ~destination:high success true)
    ~on_failure:(R.step ~destination:low failure true) ())

let progress (view : G.progress) =
  let callback = match view.callback with None -> "none" | Some Success -> "success" | Some Failure -> "failure" in
  Printf.sprintf "%d,%d,%d,%d,%s" view.pending view.succeeded view.failed view.cancelled callback

let outcome = function
  | G.Observed view -> progress view | G.Not_observed -> "not_observed"
  | G.Retired -> "retired" | G.Conflict -> "conflict" | G.Full -> "full"
  | G.Commit_unknown -> "commit_unknown" | G.Indeterminate -> "indeterminate" | G.Unavailable -> "unavailable"

let base_migrations =
  [M20261204020000_create_queue_storage.migration; M20261204020001_create_work_items.migration;
   M.create ~version:"20261205020610" ~name:"routed_batch_fixture_aggregate" ~down:None
     ~up:(Queue_storage.Job_batch.install @ Queue_storage.Chain.install @ Route_ledger.schema);
   M.create ~version:"20261205020611" ~name:"routed_batch_fixture_destinations" ~down:None
     ~up:Queue_producer.routing_schema;
   M.create ~version:"20261205020612" ~name:"routed_batch_fixture_chain_cohort" ~down:None
     ~up:Queue_producer.Chain.Routed.routing_schema]
let route_migrations = base_migrations @
  [M.create ~version:"20261205020613" ~name:"routed_batch_fixture_batch_cohort" ~down:None ~up:R.routing_schema]
let budget_migrations = route_migrations @
  [M.create ~version:"20261205020614" ~name:"routed_batch_fixture_budget" ~down:None ~up:(K.Budget.schema (budgets first second))]

let migrate env migrations =
  let config = get (Postgres.Config.migration ~uri:(Sys.getenv "FRAMEWORK_TEST_MIGRATION_URI") ()) in
  match Framework_migrate.Migrator.up ~stdenv:(env :> Caqti_eio.stdenv)
    config (M.manifest migrations) with
  | Ok steps -> string_of_int (List.length steps)
  | Error _ -> "migration_refused"

let work ?(print_origin=false) pool name destination action =
  let selected = if action = "stale_budget" then [standalone;chain;success;failure] else jobs in
  let budget = match action with
    | "stale_budget" -> Some (budgets standalone chain)
    | "managed_hold" | "managed_done" -> Some (budgets first second)
    | _ -> None in
  let bind job = B.bind job (fun context successful ->
    if print_origin then print_endline (Option.fold ~none:"absent" ~some:Framework_core.Trace_id.to_string (B.trace context));
    if action = "retry" then B.Retry
    else if not successful then B.Reject
    else if B.record_receipt context then B.Done else B.Retry) in
  let registry = register selected bind in
  let preferences = get (K.preferences [high;normal;low]) in
  let worker = get (K.create_routed ~preferences ?budgets:budget ~read_traces:print_origin ~pool registry
    (List.map (fun job -> K.Register (job, Route_ledger.prepare job)) selected)) in
  let job = List.find (fun job -> D.name job = "fixture." ^ name) selected in
  match K.claim_one_in worker ~queue:(queue destination) ~name:(D.name job) ~version:(D.version job) with
  | Ok K.Empty -> "empty"
  | Ok K.Repair_required | Error Error.Invalid_data -> "repair"
  | Error Error.Invalid_config -> "invalid_config"
  | Error Error.Database when print_origin -> "unavailable"
  | Ok K.Terminalized -> "terminalized"
  | Ok (K.Acquired _) when List.mem action ["hold";"managed_hold"] -> "acquired"
  | Ok (K.Acquired lease) ->
      let result = match K.perform lease with
        | Ok (K.Handled B.Done) ->
            if action = "pause_before_settlement" then (
              print_endline "receipt_committed";
              if read_line () <> "settle" then failwith "invalid fixture settlement command");
            K.settle lease `Succeeded
        | Ok (K.Handled B.Reject) -> K.settle lease `Rejected
        | Ok (K.Handled B.Retry) -> K.release lease
        | Ok K.Ownership_lost -> Ok K.Lost
        | Error error -> Error error in
      (match result with
       | Ok K.Current -> "current" | Ok K.Lost -> "lost"
       | Error Error.Invalid_data -> "settlement_refused"
       | Error Error.Commit_unknown -> "commit_unknown"
       | _ -> failwith "unclassified fixture settlement failure")
  | _ -> failwith "unclassified fixture claim failure"

let run pool = function
  | ["work-origin";name;destination;action] -> work ~print_origin:true pool name destination action
  | ["work";name;destination;action] -> work pool name destination action
  | ["prune"] ->
      let resolve ~name:_ ~version:_ = None in
      let resolve_routed_batch ~name ~version =
        List.find_map (fun job ->
          if D.name job = name && Int64.of_int (D.version job) = version
          then Some (Queue_maintenance.Routed_batch (job,Route_ledger.prune job)) else None) jobs in
      let report = Queue_maintenance.prune_with_routed_jobs ~pool ~resolve
        ~resolve_routed:resolve ~resolve_routed_chain:resolve ~resolve_routed_batch ~limit:32 in
      let stop = match report.stop with Empty -> "empty" | Repair_required -> "repair" | _ -> "other" in
      Printf.sprintf "%d|%s" report.pruned stop
  | [action;key;mode;origin] ->
      let id = get (D.Batch_key.id key) and plan = plan mode in
      let trace = Option.get (Framework_core.Trace_id.Adapter.of_storage origin) in
      (match action with
       | "facade" ->
           let module S = Queue_batch_submission in
           let step = S.Routed.step in
           let destination = if mode = "alternate" then normal else low in
           (match Batch_example.routed ~trace ~default:normal
               (R.submitter ~pool ~adapter:Route_ledger.adapter registry) id
               ~first:(step first true) ~second:(step ~destination second (mode <> "fail"))
               ~success:(step ~destination:high success true) ~failure:(step ~destination:low failure true) with
            | S.Observed -> "observed" | S.Commit_unknown -> "commit_unknown" | S.Retired -> "retired"
            | S.Conflict -> "conflict" | _ -> "unexpected")
       | "trace-submit" -> outcome (R.submit_traced ~trace ~pool ~adapter:Route_ledger.adapter id plan)
       | "trace-enqueue" | "trace-rollback" ->
           (match Postgres.Unit_of_work.run (Postgres.unit_of_work pool) (fun work ->
              let* value = R.enqueue_traced ~trace ~pool ~work ~adapter:Route_ledger.adapter id plan in
              if action = "trace-rollback" then Error Error.Rollback_only else Ok value) with
            | Ok value -> progress value | Error Error.Rollback_only -> "rolled_back"
            | Error Error.Conflict -> "conflict" | Error _ -> "error")
       | _ -> exit 2)
  | [action;key;mode] ->
      let id = get (D.Batch_key.id key) and plan = plan mode in
      (match action with
       | "submit" -> outcome (R.submit ~pool ~adapter:Route_ledger.adapter id plan)
       | "status" -> outcome (R.status ~pool ~lookup:Route_ledger.lookup id plan)
       | "rollback" ->
           let result = Postgres.Unit_of_work.run (Postgres.unit_of_work pool) (fun work ->
             let* _ = R.enqueue ~pool ~work ~adapter:Route_ledger.adapter id plan in Error Error.Rollback_only) in
           if result = Error Error.Rollback_only then "rolled_back" else failwith "fixture rollback failed"
       | "cancel" ->
           let authority = R.cancellation ~pool ~lookup:Route_ledger.lookup in
           (match R.cancel authority id plan with
            | G.Cancelled view -> "cancelled:" ^ progress view | G.In_flight -> "in_flight"
            | G.Receipt_present -> "receipt_present" | G.Unchanged result -> outcome result)
       | "retire" ->
           let authority = R.retirement ~pool ~lookup:Route_ledger.lookup in
           (match R.retire authority id plan with
            | G.Deleted -> "deleted" | G.Retention_pending -> "retention_pending"
            | G.Retire_unchanged result -> outcome result)
       | _ -> failwith "invalid fixture batch action")
  | _ -> failwith "invalid fixture batch command"

let () =
  let args = List.tl (Array.to_list Sys.argv) in
  if args = ["inspect"] then (
    let description = R.describe (plan "success") in
    assert (List.map (fun (item : R.member) -> item.queue) description.members = [normal;low]);
    assert (Option.map (fun (item : R.member) -> item.queue) description.success = Some high);
    assert (Option.map (fun (item : R.member) -> item.queue) description.failure = Some low);
    Yojson.Basic.to_string (K.Budget.inspect (budgets first second)) |> print_endline)
  else Eio_main.run (fun env ->
    let result = match args with
      | ["migrate-base"] -> migrate env base_migrations
      | ["migrate-routed"] -> migrate env route_migrations
      | ["trace-schema"] -> String.concat ";\n" (List.map Schema.sql Queue_storage.Trace.install)
      | ["migrate-budget"] -> migrate env budget_migrations
      | args ->
          let config = get (Postgres.Config.runtime ~uri:(Sys.getenv "QUEUE_ROUTED_BATCH_URI") ()) in
          let with_pool handle = Postgres.with_pool ~stdenv:(env :> Caqti_eio.stdenv) config handle in
          get (with_pool (fun pool ->
            match args with
            | ["nested_status";key;intruder] ->
                let original_id = get (D.Batch_key.id key) in
                let intruder_id = get (D.Batch_key.id intruder) in
                let plan = plan "success" in
                with_pool (fun another_pool ->
                  let attempted = ref false and nested = ref G.Unavailable in
                  let lookup access ~operation_id =
                    if not !attempted then (
                      attempted := true;
                      nested := R.submit ~pool:another_pool ~adapter:Route_ledger.adapter intruder_id plan);
                    Route_ledger.lookup access ~operation_id in
                  let observed = R.status ~pool ~lookup original_id plan in
                  if not !attempted then failwith "the status adapter was not entered";
                  Ok (outcome observed ^ "|" ^ outcome !nested))
            | _ -> Ok (run pool args))) in
    print_endline result)
