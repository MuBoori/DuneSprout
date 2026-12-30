open Framework_db
module Q = Query
module S = Sql_type
module W = Postgres.Work
module T = Demo_event_tables
module D = Queue_declaration
module P = Demo_report_plan
let ( let* ) = Result.bind
let number = S.int64
let scalar = S.scalar
let pair = S.pair (scalar number) (scalar number)
let first = Q.left (Q.param number)
let second = Q.right (scalar number) (Q.param number)

let insert_projection (module M:T.Projection) =
  Q.insert M.table ~params:pair [Q.set M.delivery_id first; Q.set M.report_id second]
    ~returning:(Q.pair (Q.field M.delivery_id) (Q.field M.report_id))
let index = insert_projection (module T.Index)
let audit = insert_projection (module T.Audit)
let receipt = Q.insert T.Receipt.table ~params:(scalar number)
    [Q.set T.Receipt.delivery_id (Q.param number)] ~returning:(Q.field T.Receipt.delivery_id)

type target = Index | Audit
let slot = function Index -> 0 | Audit -> 1
let job = function Index -> P.index_job | Audit -> P.audit_job
let targets = [Index; Audit]
let evidence target access = Delivery_evidence.lookup access ~slot:(slot target) ~job:(job target)

let prepare target access ~job_id ~operation_id ~encoded_payload =
  let* row = evidence target access ~job_id ~operation_id in
  if row.payload <> encoded_payload then Error Error.Invalid_data else
  if row.present then Ok (fun () -> Ok ()) else
  let insert = match target with Index -> index | Audit -> audit in
  Ok (fun () ->
    let ids = row.delivery_id, row.report_id in
    let* written = W.find access insert ids in
    if written <> ids then Error Error.Invalid_data else
    let* linked = W.find access receipt row.delivery_id in
    if linked = row.delivery_id then Ok () else Error Error.Invalid_data)

let handle context _ =
  if Queue_bootstrap.record_receipt context then Queue_bootstrap.Done else Retry
let bindings = List.map (fun target -> Queue_bootstrap.bind (job target) handle) targets
let registrations = List.map (fun target -> Queue_worker.Register (job target, prepare target)) targets

module I = T.Delivery
let marker = S.option number
let lock_delivery = Q.lock_key (Q.Key.identity I.id)
    (Q.pair (Q.field I.original_job_id) (Q.pair (Q.field I.op_key) (Q.field I.pruned_job_id)))
let mark =
  let guards = S.pair pair (scalar marker) in
  let new_marker = Q.left (Q.param marker) in
  let guard p = Q.right (scalar marker) p in
  Q.update I.table ~params:(S.pair (scalar marker) guards)
    [Q.set I.pruned_job_id new_marker]
    ~where:(Q.and_ (Q.equal I.id (guard (Q.left first)))
      (Q.and_ (Q.equal I.original_job_id (guard (Q.left second)))
         (Q.equal I.pruned_job_id (guard (Q.right pair (Q.param marker))))))
let prune target access ~operation_id ~job_id ~phase =
  let* row = evidence target access ~operation_id ~job_id in
  if phase = Queue_lifecycle.Succeeded && not row.present then Error Error.Invalid_data else
  let* locked = W.lock access lock_delivery row.delivery_id in
  match locked with
  | Some (original,(key,None)) when original = job_id && key = operation_id ->
      let* n = W.exec access mark (Some job_id,((row.delivery_id,job_id),None)) in
      if n = 1 then Ok () else Error Error.Invalid_data
  | _ -> Error Error.Invalid_data

let resolve ~name ~version =
  List.find_map (fun target ->
    let job = job target in
    if D.name job = name && Int64.of_int (D.version job) = version then
      Some (Queue_maintenance.Register (job, prune target))
    else None) targets
