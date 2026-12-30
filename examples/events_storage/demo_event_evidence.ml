open Framework_db
module T = Demo_event_tables
module Q = Query
module W = Postgres.Work
let ( let* ) = Result.bind
let number = Sql_type.int64
let projection (module P:T.Projection) =
  Q.find P.table ~params:(Sql_type.scalar number)
    (Q.pair (Q.field P.delivery_id) (Q.field P.report_id))
    ~where:(Q.equal P.delivery_id (Q.param number))
let index = projection (module T.Index)
let audit = projection (module T.Audit)
let receipt = Q.find T.Receipt.table ~params:(Sql_type.scalar number) (Q.field T.Receipt.delivery_id)
    ~where:(Q.equal T.Receipt.delivery_id (Q.param number))

let observe_effect access ~slot ~delivery_id ~report_id =
  if delivery_id <= 0L || report_id <= 0L || (slot <> 0 && slot <> 1) then Error Error.Invalid_data else
  let* indexed = W.find_opt access index delivery_id in
  let* audited = W.find_opt access audit delivery_id in
  let* recorded = W.find_opt access receipt delivery_id in
  let expected, other = if slot = 0 then indexed, audited else audited, indexed in
  match expected, other, recorded with
  | None, None, None -> Ok false
  | Some (delivery, report), None, Some linked
    when delivery = delivery_id && linked = delivery_id && report = report_id -> Ok true
  | _ -> Error Error.Invalid_data
