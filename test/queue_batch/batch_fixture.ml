open Framework_db
module D = Queue_declaration
module B = Queue_bootstrap
module P = Queue_producer
module Batch = P.Batch
module U = Postgres.Unit_of_work
module W = Postgres.Work
module Worker = Queue_worker
module Maintenance = Queue_maintenance
module Q = Query

let ( let* ) = Result.bind
let get = function Ok v -> v | Error _ -> failwith "fixture setup"
let expect error = function Error e when e = error -> () | _ -> failwith "unexpected result"

let codec = get (D.Codec.enum [1,"one"; 2,"two"] ~equal:Int.equal)
let job name version slot = get (D.declare_event_job ~name ~version ~slot ~codec)
let index = job "demo.fixture.index" 1 0
let audit = job "demo.fixture.audit" 1 1
let added = job "demo.fixture.extra" 2 7
let index_v2 = job "demo.fixture.index" 2 0
let old = Demo_work_submission.job
let registry jobs = get (B.registry (List.map (fun j -> B.Declare j) jobs)
                           (List.map (fun j -> B.bind j (fun _ _ -> B.Done)) jobs))
let first = registry [index;audit]
let upgraded = registry [index_v2;added]
let plan registry value jobs = Batch.plan registry (List.map (fun j -> Batch.Delivery (j,value)) jobs)
let first_plan = get (plan first 1 [audit;index])
let next_plan = get (plan upgraded 1 [added;index_v2])
let all_slots = List.init 8 (fun slot -> job (Printf.sprintf "demo.fixture.slot%d" slot) 1 slot)
let all_registry = registry all_slots
let full_plan = get (plan all_registry 1 (List.rev all_slots))

let marker =
  let table = Q.table "batch_fixture_markers" in
  let id = Q.column table "job_id" Sql_type.int64 in
  Q.insert table ~params:(Sql_type.scalar Sql_type.int64) [Q.set id (Q.param Sql_type.int64)] ~returning:(Q.field id)
let mark pool work id = W.with_access ~pool work (fun access ->
  let* inserted = W.find access marker id in
  if inserted = id then Ok () else Error Error.Invalid_data)
let record pool work rows =
  let rec loop = function
    | [] -> Ok "inserted"
    | (row : Batch.inserted) :: rest ->
        if row.job_id <= 0L || row.slot <> snd (D.delivery_identity row.key) then Error Error.Invalid_data
        else let* () = mark pool work row.job_id in loop rest in
  if List.map (fun (r:Batch.inserted) -> r.slot) rows <> [0;1] then Error Error.Invalid_data else loop rows

let inert _ ~operation_id:_ ~job_id:_ ~phase:_ = Ok ()
let work_adapter _ ~job_id:_ ~operation_id:_ ~encoded_payload:_ = failwith "unexpected effect"

let qualify pool config stdenv occurrence =
  let borrow f = U.run (Postgres.unit_of_work pool) f in
  let batch ?(prepare=fun () -> Ok ()) ?(registry=first) pool work decide =
    Batch.run ~pool ~work ~registry ~occurrence ~prepare ~decide:(fun () -> decide) in
  let observe pool work = batch pool work (fun _ -> Ok (Batch.Observe ())) in
  let rejected error f = expect Error.Rollback_only (borrow (fun work ->
    let* () = mark pool work 701L in expect error (f work); Ok ())) in
  let invalid = Batch.Database Error.Invalid_data in
  expect Error.Invalid_data (plan first 1 []);
  expect Error.Invalid_data (plan first 1 [index;index]);
  expect Error.Invalid_data (plan first 1 [job (D.name index) 1 0]);
  expect Error.Invalid_data (plan first 3 [index]);
  let rec cyclic = Batch.Delivery (index,1) :: cyclic in
  expect Error.Invalid_data (Batch.plan first cyclic);
  let ordinary = get (B.registry [B.Declare old] [B.bind old (fun _ _ -> B.Done)]) in
  expect Error.Invalid_data (Batch.plan ordinary [Batch.Delivery (old, Demo_work_submission.Count)]);
  let unused = {P.lookup=(fun _ ~operation_id:_ -> failwith "unexpected lookup");
                record=(fun _ ~operation_id:_ ~job_id:_ ~encoded_mode:_ ~delay_ms:_ -> failwith "unexpected record")} in
  expect B.Invalid_declaration (P.bind ~pool first index unused);
  rejected invalid (fun work -> batch pool work (fun _ -> Ok (Batch.Append (next_plan, fun _ -> Ok ()))));
  rejected (Batch.Database Error.Busy) (fun work -> batch pool work (fun _ -> Error Error.Busy));
  rejected (Batch.Database Error.Rollback_only) (fun work ->
    batch pool work (fun _ ->
      expect (Batch.Database Error.Nested_transaction) (observe pool work);
      Ok (Batch.Observe ())));
  let single = get (Demo_work_submission.bind ~pool ordinary) in
  rejected (Batch.Database Error.Rollback_only) (fun work ->
    batch pool work (fun _ ->
      expect Error.Nested_transaction (Demo_work_submission.with_admission single ~work (fun _ -> Ok ()));
      Ok (Batch.Observe ())));
  let foreign_submit () = Demo_work_submission.submit single ~operation_id:(String.make 32 'c')
      Demo_work_submission.Count ~delay_ms:0L in
  if Domain.join (Domain.spawn foreign_submit) <> P.Unavailable then failwith "foreign domain submit";
  rejected (Batch.Database Error.Rollback_only) (fun work ->
    batch pool work (fun _ ->
      let submitted = Demo_work_submission.submit single ~operation_id:(String.make 32 'c')
          Demo_work_submission.Count ~delay_ms:0L in
      if submitted <> P.Unavailable then failwith "nested standalone submit";
      Ok (Batch.Observe ())));
  rejected (Batch.Database Error.Concurrent_use) (fun work -> Eio.Switch.run (fun sw ->
    Eio.Promise.await_exn (Eio.Fiber.fork_promise ~sw (fun () -> observe pool work))));
  let escaped = get (borrow (fun work -> Ok work)) in
  expect (Batch.Database Error.Closed) (observe pool escaped);
  get (Postgres.with_pool ~stdenv config (fun foreign_pool ->
    let record _ ~operation_id:_ ~job_id:_ ~encoded_mode:_ ~delay_ms:_ =
      expect Error.Rollback_only (U.run (Postgres.unit_of_work foreign_pool) (fun foreign ->
        expect (Batch.Database Error.Nested_transaction) (observe foreign_pool foreign); Ok ()));
      Ok () in
    let composed = get (P.bind ~pool ordinary old {lookup=(fun _ ~operation_id:_ -> Ok None); record}) in
    if P.submit composed ~operation_id:(String.make 32 'd') Demo_work_submission.Count ~delay_ms:0L
       <> P.Unavailable then failwith "standalone with nested batch";
    rejected (Batch.Database Error.Closed) (fun work -> observe foreign_pool work);
    rejected (Batch.Database Error.Rollback_only) (fun work ->
      batch pool work (fun _ ->
        expect Error.Rollback_only (U.run (Postgres.unit_of_work foreign_pool) (fun foreign ->
          expect (Batch.Database Error.Nested_transaction) (observe foreign_pool foreign); Ok ()));
        Ok (Batch.Observe ())));
    Ok ()));
  expect Error.Rollback_only (borrow (fun work ->
    let* () = mark pool work 702L in
    (try ignore (batch pool work (fun _ -> raise Exit)) with Exit -> ()); Ok ()));
  print_endline "qualified"

let run pool config stdenv operation occurrence =
  let borrow f = U.run (Postgres.unit_of_work pool) f in
  let batch registry work decide = Batch.run ~pool ~work ~registry ~occurrence
      ~prepare:(fun () -> Ok ()) ~decide:(fun () -> decide) in
  let append existing work rows =
    if existing && rows <> [] then Ok (Batch.Observe "observed") else
      Ok (Batch.Append (first_plan, record pool work)) in
  let latest rows =
    let shape (r:Batch.present) =
      if fst (D.delivery_identity r.key) <> occurrence then failwith "foreign occurrence";
      Printf.sprintf "%d/%s/%Ld/%s" r.slot r.name r.version r.payload in
    Ok (Batch.Observe (String.concat "," (List.map shape rows))) in
  let worker registry jobs = get (Worker.create ~pool registry (List.map (fun j -> Worker.Register (j,work_adapter)) jobs)) in
  match operation with
  | "qualify" -> qualify pool config stdenv occurrence
  | "claim_v1" | "claim_v2" ->
      let w, j = if operation = "claim_v1" then worker first [index;audit], index
        else worker upgraded [added;index_v2], index_v2 in
      let result = get (Worker.claim_one w ~name:(D.name j) ~version:(D.version j)) in
      print_endline (match result with Worker.Empty -> "empty" | Worker.Repair_required -> "repair"
        | Worker.Terminalized -> "terminal" | Worker.Acquired _ -> "claimed")
  | "prune" | "prune_wrong" | "prune_missing" | "prune_legacy" | "prune_legacy_known" ->
      let report = if operation = "prune_legacy" || operation = "prune_legacy_known" then
        Maintenance.prune ~pool ~limit:1 ~resolve:(fun ~name:_ ~version:_ ->
          if operation = "prune_legacy_known" then Some inert else None)
        else Maintenance.prune_registered ~pool ~limit:1 ~resolve:(fun ~name ~version ->
          if operation = "prune_missing" then None else
          let matching = List.find (fun j -> D.name j = name && Int64.of_int (D.version j) = version) [index;audit] in
          Some (Maintenance.Register ((if operation = "prune_wrong" then added else matching), inert))) in
      print_endline (match report.stop with Limit when report.pruned = 1 -> "pruned"
        | Retention_blocked -> "blocked" | Repair_required -> "repair" | _ -> "unexpected")
  | _ ->
      let full = ref false in
      let result = borrow (fun work ->
        let result = match operation with
          | "eight" -> batch all_registry work (fun _ -> Ok (Batch.Append (full_plan, fun rows ->
              if List.map (fun (r:Batch.inserted) -> r.slot) rows = List.init 8 Fun.id then Ok "eight"
              else Error Error.Invalid_data)))
          | "show_v2" -> batch upgraded work latest
          | "append" -> batch first work (append false work)
          | "publish" -> batch first work (append true work)
          | "late_fail" -> batch first work (fun _ -> Ok (Batch.Append (first_plan, fun rows ->
              let* _ = record pool work rows in Error Error.Rollback_only)))
          | _ -> failwith "unknown operation" in
        match result with
        | Error Batch.Full -> full := true; Error Error.Busy
        | Error (Batch.Database e) -> Error e
        | Ok _ as ok -> ok) in
      print_endline (match result with Ok value -> value | Error Error.Commit_unknown -> "unknown"
        | Error Error.Busy when !full -> "full" | Error _ -> "refused")

let () = Eio_main.run @@ fun env ->
  let stdenv = (env :> Caqti_eio.stdenv) in
  let occurrence = get (D.occurrence_id Sys.argv.(2)) in
  let config = get (Postgres.Config.runtime ~lock_timeout_ms:5000 ~statement_timeout_ms:6000
                      ~uri:(Sys.getenv "FRAMEWORK_TEST_BATCH_URI") ()) in
  get (Postgres.with_pool ~stdenv config (fun pool -> run pool config stdenv Sys.argv.(1) occurrence; Ok ()))
