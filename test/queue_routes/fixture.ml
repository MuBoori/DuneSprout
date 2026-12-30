open Framework_db
module D = Queue_declaration
module B = Queue_bootstrap
module P = Queue_producer
module K = Queue_worker
module M = Queue_maintenance
module W = Postgres.Work
module Q = Query
module S = Sql_type
module Migration = Framework_migrate.Migration

let ( let* ) = Result.bind
let ok = function Ok value -> value | Error _ -> failwith "queue route fixture"
let high = ok (D.Queue.make "priority")
let normal = D.Queue.default
let codec = ok (D.Codec.enum [(), "count"] ~equal:( = ))
let legacy = ok (D.declare ~name:"fixture.route" ~version:65535 ~codec)
let scope () = ok (D.Uniqueness_scope.make "independent")
let routed = ok (D.declare_routed_job ~name:"fixture.route" ~version:65535 ~codec
  ~default:normal ~allow:[high] ())
let alternate = ok (D.declare_routed_job ~name:"fixture.route_two" ~version:1 ~codec
  ~default:high ~allow:[normal] ())
let unique = ok (D.declare_routed_job ~scope ~name:"fixture.unique" ~version:1 ~codec
  ~default:normal ~allow:[high] ())
let jobs = [routed;alternate;unique]
let find_job = function "legacy" -> legacy | "named" -> routed | "other" -> alternate
  | "unique" -> unique | _ -> failwith "unknown fixture job"
let declarations jobs = List.map (fun job -> B.Declare job) jobs
let registry jobs = ok (B.registry (declarations jobs)
  (List.map (fun job -> B.bind job (fun context () ->
    (* The fixture's unique job uses the actual optional trace repository. *)
    if D.name job = D.name unique && Option.is_none (B.trace context) then B.Reject
    else if B.record_receipt context then B.Done else B.Retry)) jobs))
let default_registry = registry [legacy]
let routed_registry = registry jobs

let text = S.text ~max_bytes:32 ()
let intents = Q.table "fixture_queue_route_intents"
let int_key = Q.column intents "operation_key" text
let job_key = Q.column intents "job_id" S.int64
let requested_delay = Q.column intents "delay_ms" S.int64
let destination = Q.column intents "destination" (S.option text)
let logical_name = Q.column intents "logical_name" (S.option (S.text ~max_bytes:64 ()))
let logical_version = Q.column intents "logical_version" (S.option S.int64)
let retained = Q.column intents "pruned" (S.option S.int64)
let receipts = Q.table "fixture_queue_route_receipts"
let receipt_id = Q.column receipts "job_id" S.int64

let find_intent =
  Q.find intents ~params:(S.scalar text)
    (Q.pair (Q.pair (Q.field job_key) (Q.field requested_delay))
      (Q.pair (Q.pair (Q.field destination) (Q.field retained))
        (Q.pair (Q.field logical_name) (Q.field logical_version))))
    ~where:(Q.equal int_key (Q.param text))

let has_receipt = Q.exists receipts ~params:(S.scalar S.int64)
  ~where:(Q.equal receipt_id (Q.param S.int64))

let save =
  let number = S.scalar S.int64 in
  let route = S.scalar (S.option text) in
  let identity = S.pair (S.scalar (S.option (S.text ~max_bytes:64 ()))) (S.scalar (S.option S.int64)) in
  let prior = S.pair (S.scalar text) number in
  let options = S.pair number route in
  let fields = S.pair options identity in
  let later p = Q.right prior p in
  let metadata p = later (Q.right options p) in
  Q.insert intents ~params:(S.pair prior fields)
    [Q.set int_key (Q.left (Q.left (Q.param text)));
     Q.set job_key (Q.left (Q.right (S.scalar text) (Q.param S.int64)));
     Q.set requested_delay (later (Q.left (Q.left (Q.param S.int64))));
     Q.set destination (later (Q.left (Q.right number (Q.param (S.option text)))));
     Q.set logical_name (metadata (Q.left (Q.param (S.option (S.text ~max_bytes:64 ())))));
     Q.set logical_version (metadata (Q.right (S.scalar (S.option (S.text ~max_bytes:64 ())))
       (Q.param (S.option S.int64))))]
    ~returning:(Q.field job_key)

let receipt = Q.insert receipts ~params:(S.scalar S.int64) [Q.set receipt_id (Q.param S.int64)]
  ~returning:(Q.field receipt_id)

let lookup access ~operation_id =
  let* found = W.find_opt access find_intent operation_id in
  match found with None -> Ok None
  | Some ((job_id,requested_delay_ms),((destination,pruned_job_id),identity)) ->
      let* receipt_present = W.find access has_receipt job_id in
      Ok (Some ({P.job_id;encoded_mode="count";requested_delay_ms;pruned_job_id;receipt_present},
        destination,identity))

let store access ~operation_id ~job_id ~encoded_mode ~delay_ms ~destination ~identity =
  if encoded_mode <> "count" then Error Error.Invalid_data else
  let* id = W.find access save ((operation_id,job_id),((delay_ms,destination),identity)) in
  if id = job_id then Ok () else Error Error.Invalid_data

let ordinary : P.adapter = {
  lookup=(fun access ~operation_id ->
    let* result = lookup access ~operation_id in
    match result with None -> Ok None | Some (item,None,(None,None)) -> Ok (Some item)
    | Some _ -> Error Error.Invalid_data);
  record=(fun access ~operation_id ~job_id ~encoded_mode ~delay_ms ->
    store access ~operation_id ~job_id ~encoded_mode ~delay_ms ~destination:None ~identity:(None,None))
}

let routing : P.routed_adapter = {
  lookup_routed=(fun access ~operation_id ->
    let* result = lookup access ~operation_id in
    match result with None -> Ok None
    | Some (evidence,Some route,(Some job_name,Some version)) when version >= 1L && version <= 65_535L ->
        let* destination = D.Queue.make route |> Result.map_error (fun _ -> Error.Invalid_data) in
        Ok (Some {P.evidence;job_name;job_version=Int64.to_int version;destination})
    | Some _ -> Error Error.Invalid_data);
  record_routed=(fun access ~operation_id ~job_id ~encoded_mode ~delay_ms ~job_name ~job_version ~destination ->
    store access ~operation_id ~job_id ~encoded_mode ~delay_ms
      ~destination:(Some (D.Queue.to_string destination)) ~identity:(Some job_name,Some (Int64.of_int job_version)))
}

let make_producer pool job route =
  if D.routing job = None then P.bind ~pool default_registry job ordinary
  else P.bind_routed ?destination:route ~pool routed_registry job routing

let apply_effect access ~job_id ~operation_id ~encoded_payload =
  let* found = lookup access ~operation_id in
  match found with
  | Some (evidence,_,_) when evidence.job_id = job_id && encoded_payload = evidence.encoded_mode ->
      Ok (fun () ->
        let* present = W.find access has_receipt job_id in
        if present then Ok () else
        let* id = W.find access receipt job_id in
        if id = job_id then Ok () else Error Error.Invalid_data)
  | _ -> Error Error.Invalid_data

let mark_pruned =
  let key = S.scalar text in
  let item = S.pair key (S.scalar S.int64) in
  Q.update intents ~params:(S.pair item (S.scalar (S.option S.int64)))
    [Q.set retained (Q.right item (Q.param (S.option S.int64)))]
    ~where:(Q.and_ (Q.equal int_key (Q.left (Q.left (Q.param text))))
                   (Q.equal job_key (Q.left (Q.right key (Q.param S.int64)))))

let prune access ~operation_id ~job_id ~phase:_ ~destination:expected ~identity =
  let* found = lookup access ~operation_id in
  match found with
  | Some (item,actual,stored_identity)
    when item.job_id = job_id && item.pruned_job_id=None && actual=expected && stored_identity=identity ->
      let* count = W.exec access mark_pruned ((operation_id,job_id),Some job_id) in
      if count = 1 then Ok () else Error Error.Invalid_data
  | _ -> Error Error.Invalid_data

let registrations jobs = List.map (fun job -> K.Register (job,apply_effect)) jobs
let ordered = ok (K.preferences [high;normal])
let budgets = ok (K.Budget.catalog [ok (K.Budget.group ~slot:1 ~name:"shared" ~max_leases:1
  (declarations [routed;alternate]))])
let legacy_alias = ok (D.declare ~name:(D.name alternate) ~version:1 ~codec)
let ordinary_budget = ok (K.Budget.catalog [ok (K.Budget.group ~slot:1 ~name:"shared" ~max_leases:1
  (declarations [legacy;legacy_alias]))])
let standard pool = ok (K.create ~pool default_registry (registrations [legacy]))
let named ?budgets ?(preferences=ordered) pool =
  ok (K.create_routed ?budgets ~preferences ~read_traces:true ~pool routed_registry (registrations jobs))

let base_migrations = [
  M20261204020000_create_queue_storage.migration; M20261204020001_create_work_items.migration;
  Migration.create ~version:"20261205020501" ~name:"queue_route_fixture_intents" ~down:None
    ~up:[Schema.create_table intents [Schema.key_column (Q.Key.unique int_key);
         Schema.column "job_id" S.int64; Schema.column "delay_ms" S.int64;
         Schema.column "destination" (S.option text); Schema.column "pruned" (S.option S.int64);
         Schema.column "logical_name" (S.option (S.text ~max_bytes:64 ()));
         Schema.column "logical_version" (S.option S.int64)];
         Schema.create_table receipts [Schema.id "id"; Schema.column ~unique:true "job_id" S.int64]]]
let route_migrations = base_migrations @ [
  Migration.create ~version:"20261205020502" ~name:"queue_route_fixture_enable" ~down:None
    ~up:(P.routing_schema @ Queue_storage.Trace.install @ Queue_storage.Unique.install)]
let budget_migrations = route_migrations @ [
  Migration.create ~version:"20261205020503" ~name:"queue_route_fixture_limits" ~down:None
    ~up:(K.Budget.schema budgets)]

let migration env migrations =
  let config = ok (Postgres.Config.migration ~uri:(Sys.getenv "FRAMEWORK_TEST_MIGRATION_URI") ()) in
  match Framework_migrate.Migrator.up ~stdenv:(env :> Caqti_eio.stdenv) config (Migration.manifest migrations) with
  | Ok steps -> Printf.printf "%d\n" (List.length steps)
  | Error _ -> print_endline "migration_refused"

let pool env f =
  let config = ok (Postgres.Config.runtime ~uri:(Sys.getenv "QUEUE_ROUTE_URI") ()) in
  ok (Postgres.with_pool ~stdenv:(env :> Caqti_eio.stdenv) config (fun pool -> f pool; Ok ()))

let output = function
  | P.Active_duplicate -> "duplicate"
  | P.Submission (P.Committed _) -> "committed"
  | P.Submission (P.Committed_pruned _) -> "pruned"
  | P.Submission P.Conflict -> "conflict"
  | P.Submission P.Not_observed -> "unobserved"
  | P.Submission P.Unavailable -> "unavailable"
  | P.Submission P.Commit_unknown -> "commit_unknown"
  | P.Submission P.Indeterminate -> "indeterminate"
  | P.Submission _ -> "invalid"

let destination_argument = function "implicit" -> None | value -> Some (ok (D.Queue.make value))

let process_lease = function
  | Error Error.Invalid_config -> print_endline "invalid_config"
  | Error _ -> failwith "claim failed"
  | Ok K.Repair_required -> print_endline "repair"
  | Ok K.Empty -> print_endline "empty"
  | Ok K.Terminalized -> print_endline "terminal"
  | Ok (K.Acquired lease) ->
      print_endline "acquired";
      (match read_line () with
       | "finish" ->
           let result = ok (K.perform lease) in
           assert (result = K.Handled B.Done);
           assert (ok (K.settle lease `Succeeded) = K.Current);
           print_endline "finished"
       | "release" ->
           assert (ok (K.release lease) = K.Current);
           print_endline "released"
       | _ -> failwith "unexpected lease command")

let check_declarations () =
  assert (D.name routed = D.name legacy && D.version routed = D.version legacy);
  let cases = [0L,None; 1L,Some (D.Storage.Ordinary,1); 65535L,Some (D.Storage.Ordinary,65535);
               65536L,Some (D.Storage.Routed,1); 131070L,Some (D.Storage.Routed,65535); 131071L,None] in
  List.iter (fun (encoded,expected) -> assert (D.Storage.decode_version encoded = expected)) cases;
  assert (D.Storage.version legacy = 65535L && D.Storage.version routed = 131070L);
  assert (D.Queue.make "still/unsafe" = Error D.Invalid_declaration);
  assert (Result.is_error (D.declare_routed_job ~name:"fixture.bad" ~version:1 ~codec
    ~default:normal ~allow:[normal] ()));
  assert (Result.is_error (K.preferences [high;high]));
  assert (Result.is_error (K.inspect_routes routed_registry (ok (K.preferences [ok (D.Queue.make "missing")]))))

let live env = function
  | ["migrate-base"] -> migration env base_migrations
  | ["migrate-routes"] -> migration env route_migrations
  | ["migrate-budgets"] -> migration env budget_migrations
  | ["producer"; action; name; destination; operation] ->
      pool env (fun pool ->
        let job = find_job name in
        match make_producer pool job (destination_argument destination) with
        | Error _ -> print_endline "denied"
        | Ok producer when action = "injected" ->
            let result = Submission_example.request (P.submitter producer) ~operation_id:operation () ~delay_ms:0L in
            print_endline (match result with
              | Queue_submission.Accepted -> "accepted" | Active_duplicate -> "duplicate"
              | Conflict -> "conflict" | Invalid -> "invalid" | Full -> "full"
              | Commit_unknown -> "commit_unknown" | Indeterminate -> "indeterminate"
              | Unavailable -> "unavailable" | Closed -> "closed")
        | Ok producer ->
            let result = match action with
              | "submit" -> P.submit_with_uniqueness producer ~operation_id:operation () ~delay_ms:0L
              | "trace" ->
                  let trace = Option.get (Framework_core.Trace_id.Adapter.of_storage "11111111111111111111111111111111") in
                  P.submit_traced_with_uniqueness ~trace producer ~operation_id:operation () ~delay_ms:0L
              | "status" -> P.Submission (P.status producer ~operation_id:operation () ~delay_ms:0L)
              | _ -> failwith "unknown producer mode" in
            print_endline (output result))
  | ["enqueue-rollback"; operation] ->
      pool env (fun pool ->
        let producer = ok (make_producer pool routed (Some high)) in
        let result = Postgres.Unit_of_work.run (Postgres.unit_of_work pool) (fun work ->
          P.with_admission producer ~work (fun admission ->
            let* _ = P.enqueue producer admission ~work (ok (P.operation_id operation))
              ~delay:(ok (P.delay 0L)) () in
            Error Error.Rollback_only)) in
        match result with Error Error.Rollback_only -> print_endline "rolled_back"
        | _ -> failwith "route enqueue was not rolled back")
  | ["retry"; route; source; replacement; id] ->
      pool env (fun pool ->
        let producer = ok (make_producer pool routed (destination_argument route)) in
        let result = Postgres.Unit_of_work.run (Postgres.unit_of_work pool) (fun work ->
          P.with_admission producer ~work (fun admission ->
            P.retry_exhausted producer admission ~work ~source_job_id:(Int64.of_string id)
              ~source_operation:(ok (P.operation_id source)) ~replacement:(ok (P.operation_id replacement)))) in
        match result with
        | Ok _ -> print_endline "retried"
        | Error Error.Conflict -> print_endline "conflict"
        | Error Error.Invalid_data -> print_endline "indeterminate"
        | Error _ -> failwith "retry failed")
  | ["run"; mode; count] ->
      pool env (fun pool ->
        let worker = match mode with
          | "legacy" -> standard pool
          | "order" | "repeat" | "terminal" -> named pool
          | "reverse" -> named ~preferences:(ok (K.preferences [normal;high])) pool
          | _ -> failwith "invalid worker mode" in
        let count = int_of_string count in
        let limits = ok (Queue_dispatch.limits ~slots:1 ~max_jobs:count ~max_seconds:3 ()) in
        let run () =
          let stop,_ = Eio.Promise.create () in
          Queue_dispatch.run ~clock:(Eio.Stdenv.mono_clock env) ~stop limits worker in
        let print summary =
          Printf.printf "%d %d %d\n" summary.Queue_dispatch.succeeded summary.rejected summary.errors in
        let summary = run () in
        if mode = "terminal" then
          Printf.printf "%d %d %d\n" summary.selected summary.terminalized summary.errors
        else (print summary; if mode = "repeat" then print (run ())))
  | ["implicit-claim"] ->
      pool env (fun pool ->
        let only_high = ok (K.preferences [high]) in
        let worker = ok (K.create_routed ~preferences:only_high ~pool
          (registry [legacy;alternate]) (registrations [legacy;alternate])) in
        match K.claim_one worker ~name:(D.name legacy) ~version:(D.version legacy) with
        | Error Error.Invalid_config -> print_endline "invalid_config"
        | _ -> failwith "named-only worker could use implicit default")

  | ["claim"; mode; name; queue] ->
      pool env (fun pool ->
        let job = find_job name in
        let preference = ok (D.Queue.make queue) in
        let worker = if mode = "budget" then named ~budgets pool
          else if mode = "legacy" then standard pool
          else if mode = "old_budget" then
            ok (K.create_budgeted ~budgets:ordinary_budget ~pool (registry [legacy;legacy_alias])
              (registrations [legacy;legacy_alias]))
          else named pool in
        let claim = if mode = "legacy" || mode = "old_budget" then K.claim_one worker
          else K.claim_one_in worker ~queue:preference in
        process_lease (claim ~name:(D.name job) ~version:(D.version job)))
  | ["failed"] ->
      pool env (fun pool ->
        let result = ok (M.failed ~pool ~registry:routed_registry (ok (M.failed_request ~limit:32 ()))) in
        List.iter (fun (job : M.failed_job) ->
          match job.job with Some (name,version) -> Printf.printf "%s:%d\n" name version
          | None -> print_endline "unknown") result.jobs)
  | ["legacy-prune"] ->
      pool env (fun pool ->
        let resolve ~name:_ ~version:_ = failwith "legacy resolver received routed work" in
        let report = M.prune ~pool ~resolve ~limit:1 in
        assert (report.pruned = 0 && report.stop = M.Retention_blocked);
        print_endline "blocked")
  | ["prune"] ->
      pool env (fun pool ->
        let resolve ~name ~version =
          if name = D.name legacy && version = Int64.of_int (D.version legacy)
          then Some (M.Register (legacy,prune ~destination:None ~identity:(None,None))) else None in
        let resolve_routed ~name ~version =
          List.find_map (fun job ->
            if name = D.name job && version = Int64.of_int (D.version job) then
              Some (M.Routed (job,fun access ~operation_id ~job_id ~phase ~destination ->
                prune access ~operation_id ~job_id ~phase
                  ~destination:(Some (D.Queue.to_string destination))
                  ~identity:(Some (D.name job),Some (Int64.of_int (D.version job)))))
            else None) jobs in
        let report = M.prune_with_routes ~pool ~resolve ~resolve_routed ~limit:16 in
        let stop = match report.stop with Empty -> "empty" | Repair_required -> "repair" | _ -> "other" in
        Printf.printf "%d %s\n" report.pruned stop)
  | _ -> failwith "invalid fixture mode"

let () =
  match List.tl (Array.to_list Sys.argv) with
  | ["inspect"] ->
      check_declarations ();
      print_endline (Yojson.Basic.to_string (ok (K.inspect_routes routed_registry ordered)));
      print_endline (Yojson.Basic.to_string (K.Budget.inspect budgets));
      print_endline (Yojson.Basic.to_string (K.Budget.inspect ordinary_budget))
  | args -> Eio_main.run (fun env -> live env args)
