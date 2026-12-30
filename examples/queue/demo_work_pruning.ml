open Framework_db
module Q = Query
module W = Postgres.Work
module I = Demo_work_tables.Item
module R = Demo_work_tables.Receipt
module D = Queue_declaration
module L = Queue_lifecycle
let ( let* ) = Result.bind
let scalar = Sql_type.scalar
let number = Sql_type.int64
let marker = Sql_type.option number
let item = Q.lock_key (Q.Key.unique I.op_key)
    (Q.pair (Q.pair (Q.field I.id) (Q.field I.original_job_id))
       (Q.pair (Q.field I.pruned_job_id) (Q.pair (Q.field I.mode) (Q.field I.requested_delay_ms))))
let receipt = Q.find R.table ~params:(scalar number) (Q.field R.work_item_id)
    ~where:(Q.equal R.work_item_id (Q.param number))
let mark =
  Q.update I.table ~params:(Sql_type.pair (scalar marker) (scalar number))
    [Q.set I.pruned_job_id (Q.left (Q.param marker))]
    ~where:(Q.equal I.id (Q.right (scalar marker) (Q.param number)))
let job = Demo_work_submission.job
let record access ~operation_id ~job_id ~phase =
  let* row = W.lock access item operation_id in
  match row with
  | Some ((id,original),(None,(mode,delay))) when id > 0L && original = job_id &&
      delay >= 0L && delay <= 2678400000L && Option.is_some (D.Codec.decode (D.codec job) mode) ->
      let* evidence = W.find_opt access receipt id in
      if phase = L.Succeeded && evidence <> Some id then Error Error.Invalid_data else
      let* n = W.exec access mark (Some job_id,id) in
      if n = 1 then Ok () else Error Error.Invalid_data
  | _ -> Error Error.Invalid_data
let resolve ~name ~version =
  if String.equal name (D.name job) && version = Int64.of_int (D.version job)
  then Some record else None
let prune ~pool ~limit = Queue_maintenance.prune ~pool ~resolve ~limit

let resolve_registered ~name ~version =
  Option.map (fun adapter -> Queue_maintenance.Register (job,adapter)) (resolve ~name ~version)
