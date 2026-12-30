open Framework_db
module N = Notice_tables
module T = Demo_event_tables
module D = Queue_declaration
module Q = Query
module S = Sql_type
module W = Postgres.Work
let ( let* ) = Result.bind
let scalar = S.scalar
let number = S.int64
let ids = S.pair (scalar number) (scalar number)
let first = Q.left (Q.param number)
let second = Q.right (scalar number) (Q.param number)
let exactly_one n = if n = 1 then Ok () else Error Error.Invalid_data

let deliver =
  let where p = Q.right (scalar N.read_time) p in
  let pending = where (Q.right ids (Q.param N.read_time)) in
  Q.update N.table ~params:(S.pair (scalar N.read_time) (S.pair ids (scalar N.read_time)))
    [Q.set N.delivered_ms (Q.left (Q.param N.read_time))]
    ~where:(Q.and_ (Q.and_ (Q.equal N.id (where (Q.left first))) (Q.equal N.delivery_id (where (Q.left second))))
              (Q.and_ (Q.equal N.delivered_ms pending) (Q.equal N.read_ms pending)))
let receipt = Q.insert T.Receipt.table ~params:(scalar number)
    [Q.set T.Receipt.delivery_id (Q.param number)] ~returning:(Q.field T.Receipt.delivery_id)

let prepare access ~job_id ~operation_id ~encoded_payload =
  let* row = Notice_evidence.lookup ~lock_inbox:true access ~operation_id ~job_id in
  if row.payload <> encoded_payload then Error Error.Invalid_data
  else if row.delivered then Ok (fun () -> Ok ())
  else Ok (fun () ->
    let* now = W.wall_now access in
    let* n = W.exec access deliver (Some now, ((row.notice_id, row.delivery_id), None)) in
    let* () = exactly_one n in
    let* inserted = W.find access receipt row.delivery_id in
    if inserted = row.delivery_id then Ok () else Error Error.Invalid_data)

let bindings = [Queue_bootstrap.bind Notice_plan.job (fun context _ ->
  if Queue_bootstrap.record_receipt context then Queue_bootstrap.Done else Retry)]
let registrations = [Queue_worker.Register (Notice_plan.job, prepare)]

let mark =
  let module I = T.Delivery in
  let marker = S.option number in
  let where p = Q.right (scalar marker) p in
  Q.update I.table ~params:(S.pair (scalar marker) (S.pair ids (scalar marker)))
    [Q.set I.pruned_job_id (Q.left (Q.param marker))]
    ~where:(Q.and_ (Q.and_ (Q.equal I.id (where (Q.left first))) (Q.equal I.original_job_id (where (Q.left second))))
              (Q.equal I.pruned_job_id (where (Q.right ids (Q.param marker)))))

let prune access ~operation_id ~job_id ~phase =
  let* row = Notice_evidence.lookup ~lock_inbox:false access ~operation_id ~job_id in
  if phase = Queue_lifecycle.Succeeded && not row.delivered then Error Error.Invalid_data else
  let* n = W.exec access mark (Some job_id, ((row.delivery_id, job_id), None)) in
  exactly_one n

let resolve ~name ~version =
  let job = Notice_plan.job in
  if D.name job = name && Int64.of_int (D.version job) = version then
    Some (Queue_maintenance.Register (job, prune))
  else None
