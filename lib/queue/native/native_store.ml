open Framework_db
let mode = Sql_type.text ~max_bytes:32 ()
module Item = struct
  let table = Query.table "fw_native_items"
  let column name scalar = Query.column table name scalar
  let id = column "id" Sql_type.int64
  let op_key = column "op_key" Queue_storage.Columns.operation_key
  let original_job_id = column "original_job_id" Sql_type.int64
  let mode = column "mode" mode
  let requested_delay_ms = column "requested_delay_ms" Sql_type.int64
  let pruned_job_id = column "pruned_job_id" (Sql_type.option Sql_type.int64)
end
module Receipt = struct
  let table = Query.table "fw_native_receipts"
  let work_item_id = Query.column table "work_item_id" Sql_type.int64
end
module Q = Query
module S = Sql_type
module W = Postgres.Work

let ( let* ) = Result.bind
let number = S.int64
let text = mode
let typ = S.scalar
open Item
let fields a b = Q.pair (Q.field a) (Q.field b)

let item = Q.find table ~params:(typ text)
  (Q.pair (fields id original_job_id) (Q.pair (fields mode requested_delay_ms) (Q.field pruned_job_id)))
  ~where:(Q.equal op_key (Q.param text))
module R = Receipt
let receipt = Q.find R.table ~params:(typ number) (Q.field R.work_item_id)
  ~where:(Q.equal R.work_item_id (Q.param number))

let lookup access ~operation_id =
  let* found = W.find_opt access item operation_id in
  match found with
  | None -> Ok None
  | Some ((id, job_id), ((encoded_mode, requested_delay_ms), pruned_job_id)) when id > 0L ->
      let* found = W.find_opt access receipt id in
      Ok (Some Queue_producer.{job_id; encoded_mode; requested_delay_ms;
                               pruned_job_id; receipt_present=Option.is_some found})
  | Some _ -> Error Error.Invalid_data

let insert =
  let pair = S.pair (typ text) (typ number) in
  let string_param = Q.left (Q.param text) and int_param = Q.right (typ text) (Q.param number) in
  Q.insert_if_absent table ~conflict:(Q.Key.unique op_key) ~params:(S.pair pair pair)
    [Q.set op_key (Q.left string_param); Q.set original_job_id (Q.left int_param);
     Q.set mode (Q.right pair string_param); Q.set requested_delay_ms (Q.right pair int_param)]
    ~returning:(Q.field id)

let record access ~operation_id ~job_id ~encoded_mode ~delay_ms =
  let* inserted = W.find_opt access insert ((operation_id, job_id), (encoded_mode, delay_ms)) in
  match inserted with Some id when id > 0L -> Ok () | _ -> Error Error.Invalid_data

let adapter = Queue_producer.{lookup; record}

let insert_receipt = Q.insert R.table ~params:(S.scalar S.int64)
    [Q.set R.work_item_id (Q.param S.int64)] ~returning:(Q.field R.work_item_id)

let prepare handle access ~job_id ~operation_id ~encoded_payload =
  let* found = W.find_opt access item operation_id in
  match found with
  | Some ((item_id, original), ((mode, 0L), None))
    when item_id > 0L && original = job_id && String.equal mode encoded_payload ->
      let* existing = W.find_opt access receipt item_id in
      (match existing with
       | Some id when id = item_id -> Ok (fun () -> Ok ())
       | Some _ -> Error Error.Invalid_data
       | None -> Ok (fun () ->
           let* () = handle access ~operation_id ~job_id in
           let* id = W.find access insert_receipt item_id in
           if id = item_id then Ok () else Error Error.Invalid_data))
  | _ -> Error Error.Invalid_data
