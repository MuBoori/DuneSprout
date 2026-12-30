open Framework_db
module T = Demo_event_tables
module R = T.Request
module W = Postgres.Work
module Q = Query
module S = Sql_type
let ( let* ) = Result.bind
let n = S.int64
let typ = S.scalar
let lookup column scalar = Q.equal column (Q.param scalar)
let acquire = Demo_event_store.acquire
let capacity = Demo_event_store.capacity
let occurrence = Demo_event_store.occurrence
let deliveries = Demo_event_store.deliveries
let request = Q.find R.table ~params:(typ n) (Q.field R.id) ~where:(lookup R.occurrence_id n)
let add_request = Q.insert R.table ~params:(typ n) [Q.set R.occurrence_id (Q.param n)] ~returning:(Q.field R.id)

let create access ~key ~event_name ~event_version ~payload ~count ~retained =
  let* id = Demo_event_store.create_occurrence access ~key ~event_name ~event_version ~payload ~count ~retained in
  let* report = W.find access add_request id in
  if report > 0L then Ok id else Error Error.Invalid_data

let record access ~occurrence ~slot ~order ~listener ~version ~job ~job_version ~key ~job_id =
  let* _ = Demo_event_store.record_delivery access ~occurrence ~slot ~order ~listener ~version ~job ~job_version ~key ~job_id in
  Ok ()
