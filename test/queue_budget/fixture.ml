open Framework_db
module D = Queue_declaration
module B = Queue_bootstrap
module W = Queue_worker
module Work = Postgres.Work
module P = Queue_producer
module Q = Query
module S = Sql_type

let ( let* ) = Result.bind
let ok = function Ok value -> value | Error _ -> failwith "queue budget fixture"
let job label =
  let codec = ok (D.Codec.enum [(), "count"] ~equal:( = )) in
  ok (D.declare ~name:label ~version:1 ~codec)

let fast = job "fixture.fast"
let slow = job "fixture.slow"
let other = job "fixture.other"
let additional = job "fixture.additional"
let ordinary = job "fixture.ordinary"
let jobs = [fast; slow; other; additional; ordinary]
let declarations = List.map (fun job -> B.Declare job) jobs
let by_name name = List.find (fun job -> D.name job = name) jobs
let members = [B.Declare fast; B.Declare slow]
let group max_leases = ok (W.Budget.group ~slot:1 ~name:"shared" ~max_leases members)
let independent =
  ok (W.Budget.group ~slot:2 ~name:"independent" ~max_leases:2 [B.Declare other; B.Declare additional])
let budgets maximum = ok (W.Budget.catalog [group maximum; independent])

let registry = ok (B.registry declarations
  (List.map (fun job -> B.bind job (fun context () ->
    if B.record_receipt context then B.Done else B.Retry)) jobs))

let intents = Q.table "fixture_budget_intents"
let key_type = S.text ~max_bytes:32 ()
let intent_key = Q.column intents "operation_key" key_type
let intent_job = Q.column intents "job_id" S.int64
let intent_delay = Q.column intents "delay_ms" S.int64
let receipts = Q.table "fixture_budget_receipts"
let receipt_job = Q.column receipts "job_id" S.int64
let find_intent =
  Q.find intents ~params:(S.scalar key_type) (Q.pair (Q.field intent_job) (Q.field intent_delay))
    ~where:(Q.equal intent_key (Q.param key_type))
let has_receipt = Q.exists receipts ~params:(S.scalar S.int64)
    ~where:(Q.equal receipt_job (Q.param S.int64))
let record_intent =
  let number = S.scalar S.int64 in
  Q.insert intents ~params:(S.pair (S.scalar key_type) (S.pair number number))
    [Q.set intent_key (Q.left (Q.param key_type));
     Q.set intent_job (Q.right (S.scalar key_type) (Q.left (Q.param S.int64)));
     Q.set intent_delay (Q.right (S.scalar key_type) (Q.right number (Q.param S.int64)))]
    ~returning:(Q.field intent_job)
let receipt = Q.insert receipts ~params:(S.scalar S.int64)
    [Q.set receipt_job (Q.param S.int64)] ~returning:(Q.field receipt_job)

let producer : P.adapter = {
  lookup = (fun access ~operation_id ->
    let* found = Work.find_opt access find_intent operation_id in
    match found with None -> Ok None | Some (job_id, requested_delay_ms) ->
      let* receipt_present = Work.find access has_receipt job_id in
      Ok (Some {P.job_id; encoded_mode="count"; requested_delay_ms;
                pruned_job_id=None; receipt_present}));
  record = (fun access ~operation_id ~job_id ~encoded_mode ~delay_ms ->
    if encoded_mode <> "count" then Error Error.Invalid_data else
    let* inserted = Work.find access record_intent (operation_id,(job_id,delay_ms)) in
    if inserted = job_id then Ok () else Error Error.Invalid_data)
}

let worker access ~job_id ~operation_id ~encoded_payload =
  let* present = Work.find_opt access find_intent operation_id in
  match present with
  | Some (expected,_) when expected = job_id && encoded_payload = "count" ->
      Ok (fun () ->
        let* found = Work.find access has_receipt job_id in
        if found then Ok () else
        let* inserted = Work.find access receipt job_id in
        if inserted = job_id then Ok () else Error Error.Invalid_data)
  | _ -> Error Error.Invalid_data

let registration = List.map (fun job -> W.Register (job,worker)) jobs
let schema =
  W.Budget.schema (budgets 1) @ Queue_storage.Chain.install @ Queue_storage.Job_batch.install @
  [Schema.create_table intents [Schema.key_column (Q.Key.unique intent_key);
      Schema.column "job_id" S.int64; Schema.column "delay_ms" S.int64];
   Schema.create_table receipts [Schema.key_column (Q.Key.unique receipt_job)]]

let check_declarations () =
  let invalid expected = match expected with Error B.Invalid_declaration -> () | _ -> failwith "invalid catalog accepted" in
  invalid (W.Budget.group ~slot:0 ~name:"missing" ~max_leases:1 members);
  invalid (W.Budget.group ~slot:1 ~name:"wrong/character" ~max_leases:1 members);
  invalid (W.Budget.group ~slot:1 ~name:"empty" ~max_leases:1 []);
  invalid (W.Budget.group ~slot:1 ~name:"large" ~max_leases:33 members);
  invalid (W.Budget.group ~slot:1 ~name:"duplicate" ~max_leases:1 (members @ members));
  invalid (W.Budget.catalog [group 1; group 2]);
  let overlap = ok (W.Budget.group ~slot:3 ~name:"overlap" ~max_leases:1 [B.Declare slow]) in
  invalid (W.Budget.catalog [group 1; overlap]);
  let reordered = ok (W.Budget.group ~slot:1 ~name:"shared" ~max_leases:1 (List.rev members)) in
  let catalog = ok (W.Budget.catalog [independent;reordered]) in
  if W.Budget.inspect (budgets 1) <> W.Budget.inspect catalog then failwith "noncanonical catalog"

let ready () = print_endline "ready"; match read_line () with "claim" -> () | _ -> failwith "invalid claim barrier"

let claim worker job =
  ready ();
  match W.claim_one worker ~name:(D.name job) ~version:1 with
  | Ok W.Empty -> print_endline "empty"
  | Ok W.Terminalized -> print_endline "terminalized"
  | Ok W.Repair_required -> print_endline "repair"
  | Error Error.Invalid_config -> print_endline "invalid_config"
  | Error Error.Database -> print_endline "database"
  | Error _ -> failwith "claim failed"
  | Ok (W.Acquired lease) ->
      print_endline "acquired";
      let rec loop () =
        match read_line () with
        | "finish" ->
            assert (ok (W.perform lease) = W.Handled B.Done);
            assert (ok (W.settle lease `Succeeded) = W.Current);
            print_endline "finished"
        | "renew" -> assert (ok (W.renew lease) = W.Current); print_endline "renewed"; loop ()
        | "stale" ->
            assert (ok (W.renew lease) = W.Lost);
            assert (ok (W.settle lease `Succeeded) = W.Lost);
            print_endline "lost"
        | "release" -> assert (ok (W.release lease) = W.Current); print_endline "released"
        | _ -> failwith "unexpected worker command"
      in
      loop ()

let with_pool env f =
  Eio_main.run (fun env_eio ->
    let stdenv = (env_eio :> Caqti_eio.stdenv) in
    let config = ok (Postgres.Config.runtime ~statement_timeout_ms:12000 ~lock_timeout_ms:8000
        ~uri:(Sys.getenv env) ()) in
    ok (Postgres.with_pool ~stdenv config (fun pool -> f pool; Ok ())))

let make_worker pool kind =
  match kind with
  | "stock" -> ok (W.create ~pool registry registration)
  | "matched" -> ok (W.create_budgeted ~budgets:(budgets 1) ~pool registry registration)
  | "mismatch" -> ok (W.create_budgeted ~budgets:(budgets 2) ~pool registry registration)
  | _ -> failwith "unknown worker configuration"

module Migration = Framework_migrate.Migration

let migrate with_budget =
  let base = [M20261204020000_create_queue_storage.migration;
              M20261204020001_create_work_items.migration] in
  let migrations =
    if with_budget then
      base @ [Migration.create ~version:"20261205020500" ~name:"add_queue_budget"
                ~up:schema ~down:None]
    else base in
  Eio_main.run (fun env ->
    let stdenv = (env :> Caqti_eio.stdenv) in
    let config = ok (Postgres.Config.migration ~uri:(Sys.getenv "FRAMEWORK_TEST_MIGRATION_URI") ()) in
    let result = ok (Framework_migrate.Migrator.up ~stdenv config (Migration.manifest migrations)) in
    Printf.printf "%d\n" (List.length result))

let () =
  match Array.to_list Sys.argv with
  | [_; "inspect"] ->
      check_declarations ();
      print_endline (Yojson.Basic.to_string (W.Budget.inspect (budgets 1)))
  | [_; "install-default"] -> migrate false
  | [_; "install"] -> migrate true
  | [_; "enqueue"; name; operation_id] ->
      with_pool "QUEUE_BUDGET_PRODUCER_URI" (fun pool ->
        let bound = ok (P.bind ~pool registry (by_name name) producer) in
        match P.submit bound ~operation_id () ~delay_ms:0L with
        | P.Committed {receipt_present=false;_} -> print_endline "enqueued"
        | _ -> failwith "enqueue failed")
  | [_; "worker"; kind; name] ->
      with_pool "QUEUE_BUDGET_WORKER_URI" (fun pool -> claim (make_worker pool kind) (by_name name))
  | _ -> failwith "invalid queue fixture mode"
