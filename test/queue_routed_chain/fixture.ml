open Framework_db
module D = Queue_declaration
module B = Queue_bootstrap
module K = Queue_worker
module Chain = Queue_producer.Chain
module Routed = Chain.Routed
let get = function Ok value -> value | Error _ -> failwith "routed chain fixture"
let queue name = get (D.Queue.make name)
let high = queue "priority"
let low = queue "bulk"
let normal = D.Queue.default
let codec = get (D.Codec.enum [true,"count";false,"summary"] ~equal:Bool.equal)
let job name default allow = get
  (D.declare_routed_chain_job ~name:("fixture." ^ name) ~version:65535 ~codec ~default ~allow)
let first = job "first" high [normal]
let second = job "second" normal [high;low]
let success = job "success" normal [low]
let failure = job "failure" high [low]
let ordinary_chain = get (D.declare_chain_job ~name:"fixture.ordinary" ~version:1 ~codec)
let declarations = [first;second;success;failure;ordinary_chain]
let registry = get (B.registry (List.map (fun job -> B.Declare job) declarations)
  (List.map (fun job -> B.bind job (fun _ _ -> failwith "declaration-only fixture")) declarations))

let check_declarations () =
  let cases = [131070L,None; 131071L,Some 1; 196605L,Some 65535; 196606L,None] in
  List.iter (fun (physical, logical) ->
    assert (D.Storage.decode_routed_chain_version physical = logical)) cases;
  let steps = [Routed.step first true; Routed.step ~destination:low second false] in
  let plan = get (Routed.plan registry ~default:normal ~on_success:(Routed.step success true)
    ~on_failure:(Routed.step ~destination:low failure false) steps) in
  assert (Result.is_error (Routed.plan registry ~default:low steps));
  assert (Result.is_error (Routed.plan registry [Routed.step ordinary_chain true; Routed.step first false]));
  assert (Result.is_error (Chain.plan registry [Chain.Step (first,true); Chain.Step (second,false)]));
  let entry = get (Chain.Catalog.register_routed ~name:"fixture.dispatch" ~version:1 plan) in
  let catalog = get (Chain.Catalog.create registry [entry]) in
  assert (Chain.Catalog.find catalog ~name:"fixture.dispatch" ~version:1 = None);
  assert (Option.is_some (Chain.Catalog.find_routed catalog ~name:"fixture.dispatch" ~version:1));
  assert (Chain.Catalog.descriptions catalog = [])


let ( let* ) = Result.bind
let plan mode =
  let destination = match mode with "alternate" -> normal | _ -> low in
  get (Routed.plan registry ~default:normal
    ~on_success:(Routed.step success true)
    ~on_failure:(Routed.step ~destination:low failure true)
    [Routed.step first true; Routed.step ~destination second (mode <> "fail")])

let standalone = get (D.declare_routed_job ~name:"fixture.first" ~version:65535
  ~codec ~default:normal ~allow:[high] ())
let budgets job =
  let group = get (K.Budget.group ~slot:1 ~name:"fixture.group" ~max_leases:1 [B.Declare job]) in
  get (K.Budget.catalog [group])

let inspect () =
  let module Catalog = Chain.Catalog in
  let ordinary = get (Chain.plan registry [Chain.Step (ordinary_chain,true); Chain.Step (ordinary_chain,false)]) in
  let catalog = get (Catalog.create registry [
    get (Catalog.register ~name:"fixture.legacy" ~version:1 ordinary);
    get (Catalog.register_routed ~name:"fixture.dispatch" ~version:1 (plan "success"))
  ]) in
  let version,jobs,chains = match Queue_discovery.inspect_contract ~baseline:7 ~chains:catalog registry with
    | Ok result -> result | Error () -> failwith "routed chain catalog cannot be projected" in
  Yojson.Basic.to_string (`Assoc (["manifest_version", `Int version; "jobs", `List jobs;
                                  "budget", K.Budget.inspect (budgets first)] @ chains)) |> print_endline

let phase = function
  | Chain.Dormant -> "dormant" | Chain.Waiting -> "waiting" | Chain.Leased -> "leased"
  | Chain.Succeeded -> "succeeded" | Chain.Failed _ -> "failed"
  | Chain.Stopped -> "stopped" | Chain.Pruned _ -> "pruned"

let print (observation : Chain.observation) =
  let outcome = match observation.chain with
    | Chain.Observed phases -> String.concat "," (List.map phase phases)
    | Chain.Not_observed -> "not_observed" | Chain.Conflict -> "conflict"
    | Chain.Retired -> "retired" | Chain.Full -> "full" | Chain.Commit_unknown -> "commit_unknown"
    | Chain.Indeterminate -> "indeterminate" | Chain.Unavailable -> "unavailable" in
  Printf.printf "%s|%s|%s\n" outcome
    (Option.fold ~none:"absent" ~some:phase observation.on_success)
    (Option.fold ~none:"absent" ~some:phase observation.on_failure)

module Migration = Framework_migrate.Migration
let base_migrations = [
  M20261204020000_create_queue_storage.migration;
  M20261204020001_create_work_items.migration;
  Migration.create ~version:"20261205020510" ~name:"routed_chain_fixture_prepare" ~down:None
    ~up:(Queue_storage.Chain.install @ Route_ledger.schema);
  Migration.create ~version:"20261205020511" ~name:"routed_chain_fixture_callbacks" ~down:None
    ~up:Queue_storage.Chain.callbacks_install;
  Migration.create ~version:"20261205020512" ~name:"routed_chain_fixture_destinations" ~down:None
    ~up:Queue_producer.routing_schema;
]
let route_migrations = base_migrations @ [
  Migration.create ~version:"20261205020513" ~name:"routed_chain_fixture_cohort" ~down:None
    ~up:Routed.routing_schema]
let budget_migrations = route_migrations @ [
  Migration.create ~version:"20261205020514" ~name:"routed_chain_fixture_budget" ~down:None
    ~up:(K.Budget.schema (budgets first))]


let migrate env migrations =
  let config = get (Postgres.Config.migration ~uri:(Sys.getenv "FRAMEWORK_TEST_MIGRATION_URI") ()) in
  match Framework_migrate.Migrator.up ~stdenv:(env :> Caqti_eio.stdenv)
    config (Migration.manifest migrations) with
  | Ok steps -> Printf.printf "%d\n" (List.length steps)
  | Error _ -> print_endline "migration_refused"

let with_pool env run =
  let config = get (Postgres.Config.runtime ~uri:(Sys.getenv "QUEUE_ROUTED_CHAIN_URI") ()) in
  get (Postgres.with_pool ~stdenv:(env :> Caqti_eio.stdenv) config (fun pool -> run pool; Ok ()))

let work pool name destination action =
  let declarations = if action = "stale_budget" then standalone :: List.tl declarations else declarations in
  let budget = match action with
    | "stale_budget" -> Some (budgets standalone)
    | "managed_hold" | "managed_done" -> Some (budgets first)
    | _ -> None in
  let bind job = B.bind job (fun context successful ->
    if action = "retry" then B.Retry else
    if not successful then B.Reject else
    if B.record_receipt context then B.Done else B.Retry) in
  let registry = get (B.registry (List.map (fun job -> B.Declare job) declarations)
    (List.map bind declarations)) in
  let prefs = get (K.preferences [normal;high;low]) in
  let worker = get (K.create_routed ~preferences:prefs ?budgets:budget ~pool registry
    (List.map (fun job -> K.Register (job,Route_ledger.prepare job)) declarations)) in
  match K.claim_one_in worker ~queue:(queue destination) ~name:("fixture." ^ name) ~version:65535 with
  | Error Error.Invalid_config -> print_endline "invalid_config"
  | Ok K.Empty -> print_endline "empty"
  | Ok K.Repair_required | Error Error.Invalid_data -> print_endline "repair"
  | Ok K.Terminalized -> print_endline "terminalized"
  | Ok (K.Acquired _) when action = "managed_hold" -> print_endline "acquired"
  | Ok (K.Acquired lease) ->
      let result = match get (K.perform lease) with
        | K.Handled B.Done ->
            if action = "pause_before_settlement" then (
              print_endline "receipt_committed";
              if read_line () <> "settle" then failwith "invalid settlement command");
            K.settle lease `Succeeded
        | K.Handled B.Reject -> K.settle lease `Rejected
        | K.Handled B.Retry -> K.release lease
        | K.Ownership_lost -> Ok K.Lost in
      (match result with
       | Ok K.Current -> print_endline "current"
       | Ok K.Lost -> print_endline "lost"
       | Error Error.Invalid_data -> print_endline "settlement_refused"
       | Error Error.Commit_unknown -> print_endline "commit_unknown"
       | _ -> failwith "routed chain settlement failed")
  | _ -> failwith "routed chain claim failed"

let route_pool pool = function
  | ["work";name;destination;action] -> work pool name destination action
  | ["prune"] ->
      let resolve ~name:_ ~version:_ = None in
      let resolve_routed_chain ~name ~version =
        List.find_map (fun job -> if D.name job = name && Int64.of_int (D.version job) = version
          then Some (Queue_maintenance.Routed (job,Route_ledger.prune job)) else None) declarations in
      let resolve_routed ~name ~version =
        if name <> "fixture.first" || version <> 65535L then None else
        let mark _ ~operation_id ~job_id:_ ~phase:_ ~destination =
          if operation_id = String.make 32 'b' && destination = normal then Ok ()
          else Error Error.Invalid_data in
        Some (Queue_maintenance.Routed (standalone,mark)) in
      let report = Queue_maintenance.prune_with_routed_chains ~pool ~resolve
        ~resolve_routed ~resolve_routed_chain ~limit:32 in
      let stop = match report.stop with Empty -> "empty" | Repair_required -> "repair" | _ -> "other" in
      Printf.printf "%d|%s\n" report.pruned stop
  | ["facade";key;mode;origin] ->
      let module S = Queue_chain_submission in
      let step = S.Routed.step in
      let id = get (D.Chain_key.id key) in
      let trace = Option.get (Framework_core.Trace_id.Adapter.of_storage origin) in
      let destination = if mode = "alternate" then normal else low in
      let result = Chain_example.routed ~trace ~default:normal
        (Routed.submitter ~pool ~adapter:Route_ledger.adapter registry) id
        ~first ~value:true ~second ~next:(mode <> "fail") ~destination
        ~on_success:(step success true) ~on_failure:(step ~destination:low failure true) () in
      print_endline (match result with S.Observed -> "observed" | S.Retired -> "retired"
        | S.Commit_unknown -> "commit_unknown" | S.Unavailable -> "unavailable"
        | S.Conflict -> "conflict" | _ -> "unexpected")
  | [action; id; mode] ->
      let id = get (D.Chain_key.id id) and plan = plan mode in
      (match action with
       | "submit" -> print (Routed.submit ~pool ~adapter:Route_ledger.adapter id plan)
       | "status" -> print (Routed.status ~pool ~lookup:Route_ledger.lookup id plan)
       | "rollback" ->
           let result = Postgres.Unit_of_work.run (Postgres.unit_of_work pool) (fun work ->
             let* _ = Routed.enqueue ~pool ~work ~adapter:Route_ledger.adapter id plan in
             Error Error.Rollback_only) in
           if result = Error Error.Rollback_only then print_endline "rolled_back"
           else failwith "routed chain rollback failed"
       | "cancel" ->
           let authority = Routed.cancellation ~pool ~lookup:Route_ledger.lookup in
           (match Routed.cancel authority id plan with
            | Chain.Cancelled -> print_endline "cancelled"
            | Chain.In_flight -> print_endline "in_flight"
            | Chain.Receipt_present -> print_endline "receipt"
            | Chain.Unchanged _ -> print_endline "unchanged")
       | _ -> failwith "invalid routed chain operation")
  | _ -> failwith "invalid routed chain fixture mode"

let () =
  match List.tl (Array.to_list Sys.argv) with
  | ["inspect"] -> inspect ()
  | ["declarations"] -> check_declarations ()
  | ["trace-schema"] -> print_endline (String.concat ";\n" (List.map Schema.sql Queue_storage.Trace.install))
  | ["migrate-base"] -> Eio_main.run (fun env -> migrate env base_migrations)
  | ["migrate-routed"] -> Eio_main.run (fun env -> migrate env route_migrations)
  | ["migrate-budget"] -> Eio_main.run (fun env -> migrate env budget_migrations)
  | args -> Eio_main.run (fun env -> with_pool env (fun pool -> route_pool pool args))
