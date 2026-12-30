open Framework_db
module D = Queue_declaration
module P = Queue_producer
module W = Postgres.Work
module Q = Query
module S = Sql_type
module Routed = P.Job_batch.Routed
module L = Queue_lifecycle
module Batch = Queue_storage.Job_batch

let ( let* ) = Result.bind
let intents = Q.table "fixture_routed_batch_intents"
let receipts = Q.table "fixture_routed_batch_receipts"
let key_type = S.text ~max_bytes:32 ()
let name_type = S.text ~max_bytes:64 ()
let digest_type = S.text ~max_bytes:64 ()
let operation = Q.column intents "operation_key" key_type
let job_id = Q.column intents "job_id" S.int64
let payload = Q.column intents "payload" key_type
let name = Q.column intents "job_name" name_type
let version = Q.column intents "job_version" S.int64
let queue = Q.column intents "queue_name" key_type
let digest = Q.column intents "plan_digest" digest_type
let marker = Q.column intents "pruned_job_id" (S.option S.int64)
let disposition = Q.column intents "archived_phase" (S.option S.int64)
let receipt_job = Q.column receipts "job_id" S.int64

let schema =
  [Schema.create_table intents
    [Schema.key_column (Q.Key.unique operation); Schema.column "job_id" S.int64;
     Schema.column "payload" key_type; Schema.column "job_name" name_type;
     Schema.column "job_version" S.int64; Schema.column "queue_name" key_type;
     Schema.column "plan_digest" digest_type; Schema.column "pruned_job_id" (S.option S.int64);
     Schema.column "archived_phase" (S.option S.int64)];
   Schema.create_table receipts [Schema.key_column (Q.Key.unique receipt_job)]]

let fields a b = Q.pair (Q.field a) (Q.field b)
let type_pair a b = S.pair (S.scalar a) (S.scalar b)
let parameters1 = type_pair key_type S.int64
let parameters2 = type_pair key_type name_type
let parameters3 = type_pair S.int64 key_type
let parameters4 = S.scalar digest_type
let content = S.pair (S.pair parameters1 parameters2) (S.pair parameters3 parameters4)
let a p = Q.left (Q.left p)
let b p = Q.left (Q.right parameters1 p)
let c p = Q.right (S.pair parameters1 parameters2) (Q.left p)
let d p = Q.right (S.pair parameters1 parameters2) (Q.right parameters3 p)
let first scalar = Q.left (Q.param scalar)
let second left right = Q.right (S.scalar left) (Q.param right)

let append = Q.insert intents ~params:content
    [Q.set operation (a (first key_type)); Q.set job_id (a (second key_type S.int64));
     Q.set payload (b (first key_type)); Q.set name (b (second key_type name_type));
     Q.set version (c (first S.int64)); Q.set queue (c (second S.int64 key_type));
     Q.set digest (d (Q.param digest_type))]
    ~returning:(Q.field job_id)

let find = Q.find intents ~params:(S.scalar key_type)
    (Q.pair (fields job_id payload)
      (Q.pair (fields name version) (Q.pair (Q.field queue) (Q.pair (Q.field digest) (fields marker disposition)))))
    ~where:(Q.equal operation (Q.param key_type))

let present = Q.exists receipts ~params:(S.scalar S.int64) ~where:(Q.equal receipt_job (Q.param S.int64))
let record = Q.insert receipts ~params:(S.scalar S.int64)
  [Q.set receipt_job (Q.param S.int64)] ~returning:(Q.field receipt_job)

let disposition_code = function
  | L.Archived_success -> 1L | L.Archived_failure -> 2L | L.Archived_stop -> 3L

let decode_disposition = function
  | None -> Ok None
  | Some 1L -> Ok (Some L.Archived_success)
  | Some 2L -> Ok (Some L.Archived_failure)
  | Some 3L -> Ok (Some L.Archived_stop)
  | Some _ -> Error Error.Invalid_data

let lookup access ~operation_id =
  let* result = W.find_opt access find operation_id in
  match result with
  | None -> Ok None
  | Some ((job_id,encoded_mode),((job_name,version),(queue,(plan_digest,(pruned_job_id,archived_phase)))))
    when version >= 1L && version <= 65535L ->
      let* destination = D.Queue.make queue |> Result.map_error (fun _ -> Error.Invalid_data) in
      let* archived = decode_disposition archived_phase in
      let* receipt_present = W.find access present job_id in
      let evidence = {P.job_id;encoded_mode;requested_delay_ms=0L;pruned_job_id;receipt_present} in
      let intent = {P.evidence;job_name;job_version=Int64.to_int version;destination} in
      Ok (Some {Routed.intent;plan_digest;archived})
  | Some _ -> Error Error.Invalid_data

let adapter = {
  Routed.lookup;
  record=(fun access ~operation_id ~job_id ~encoded_mode ~job_name ~job_version ~destination ~plan_digest ->
    let* inserted = W.find access append (((operation_id,job_id),(encoded_mode,job_name)),
      ((Int64.of_int job_version,D.Queue.to_string destination),plan_digest)) in
    if inserted = job_id then Ok () else Error Error.Invalid_data)
}

let pin access ~job_id ~operation_id =
  let* key,position = Option.to_result ~none:Error.Invalid_data (D.Batch_key.read operation_id) in
  let* header = Batch.get access key in
  let* header = Option.to_result ~none:Error.Invalid_data header in
  if Batch.job header position <> Some job_id then Error Error.Invalid_data
  else
    let* digest,(_,_,queue) = Batch.routed_member header position in
    Ok (digest,queue)

let identity_agrees job intent = intent.P.job_name = D.name job && intent.job_version = D.version job

let prepare job access ~job_id ~operation_id ~encoded_payload =
  let* stored = lookup access ~operation_id in
  match stored with
  | Some item when identity_agrees job item.intent && item.intent.evidence.job_id = job_id &&
                   item.intent.evidence.encoded_mode = encoded_payload &&
                   item.intent.evidence.pruned_job_id = None && item.archived = None ->
      let* digest, destination = pin access ~job_id ~operation_id in
      if digest <> item.plan_digest || destination <> item.intent.destination
      then Error Error.Invalid_data else
      Ok (fun () ->
        let* exists = W.find access present job_id in
        if exists then Ok () else
        let* inserted = W.find access record job_id in
        if inserted = job_id then Ok () else Error Error.Invalid_data)
  | _ -> Error Error.Invalid_data

let mark = Q.update intents
    ~params:(S.pair parameters1 (type_pair (S.option S.int64) (S.option S.int64)))
    [Q.set marker (Q.right parameters1 (first (S.option S.int64)));
     Q.set disposition (Q.right parameters1 (second (S.option S.int64) (S.option S.int64)))]
    ~where:(Q.and_ (Q.equal operation (Q.left (first key_type)))
                   (Q.equal job_id (Q.left (second key_type S.int64))))

let prune job access ~operation_id ~job_id ~phase ~destination =
  let* stored = lookup access ~operation_id in
  let* digest,pinned = pin access ~job_id ~operation_id in
  match stored with
  | Some item when identity_agrees job item.intent && item.intent.evidence.job_id = job_id &&
                   item.intent.evidence.pruned_job_id = None && item.archived = None &&
                   item.intent.destination = destination && pinned = destination &&
                   digest = item.plan_digest ->
      let* affected = W.exec access mark ((operation_id,job_id),(Some job_id, Some (disposition_code phase))) in
      if affected = 1 then Ok () else Error Error.Invalid_data
  | _ -> Error Error.Invalid_data
