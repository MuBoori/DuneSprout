open Framework_db
module T = Demo_work_tables
module I = T.Item
module R = T.Receipt
module W = Postgres.Work
module Q = Query
module S = Sql_type
let ( let* ) = Result.bind

let item =
  let key = Queue_storage.Columns.operation_key in
  Q.find I.table ~params:(S.scalar key)
    (Q.pair (Q.pair (Q.field I.id) (Q.field I.original_job_id))
            (Q.pair (Q.field I.mode) (Q.field I.pruned_job_id)))
    ~where:(Q.equal I.op_key (Q.param key))
let receipt = Q.find R.table ~params:(S.scalar S.int64) (Q.field R.work_item_id)
    ~where:(Q.equal R.work_item_id (Q.param S.int64))
let insert = Q.insert R.table ~params:(S.scalar S.int64)
    [Q.set R.work_item_id (Q.param S.int64)] ~returning:(Q.field R.work_item_id)

let prepare access ~job_id ~operation_id ~encoded_payload =
  let* found = W.find_opt access item operation_id in
  match found with
  | Some ((item_id, original), (mode, None))
    when item_id > 0L && original = job_id && String.equal mode encoded_payload ->
      let* existing = W.find_opt access receipt item_id in
      (match existing with
       | Some id when id = item_id -> Ok (fun () -> Ok ())
       | Some _ -> Error Error.Invalid_data
       | None -> Ok (fun () ->
           let* id = W.find access insert item_id in
           if id = item_id then Ok () else Error Error.Invalid_data))
  | _ -> Error Error.Invalid_data
