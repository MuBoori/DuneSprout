open Framework_db
module T = Demo_event_tables
module O = T.Occurrence
module D = T.Delivery
module N = Notice_tables
module P = Notice_plan
module K = Queue_declaration
module Q = Query
module W = Postgres.Work
let ( let* ) = Result.bind
let scalar = Sql_type.scalar
let number = Sql_type.int64
let fields a b = Q.pair (Q.field a) (Q.field b)

let occurrence = Q.find O.table ~params:(scalar T.event_key)
    (Q.pair (fields O.id O.event_name)
       (Q.pair (fields O.event_version O.payload) (fields O.plan_version O.plan_count)))
    ~where:(Q.equal O.event_key (Q.param T.event_key))
let plan = Q.select D.table ~params:(scalar number)
    (Q.pair (fields D.id D.occurrence_id) (Q.pair (fields D.slot D.ordinal)
       (Q.pair (fields D.listener_name D.listener_version) (Q.pair (fields D.job_name D.job_version)
          (Q.pair (fields D.op_key D.original_job_id) (Q.field D.pruned_job_id))))))
    ~where:(Q.equal D.occurrence_id (Q.param number)) ~order_by:[Q.asc D.id] ~limit:2
let inbox_projection = Q.pair (fields N.id N.occurrence_id)
    (Q.pair (fields N.delivery_id N.content) (fields N.delivered_ms N.read_ms))
let inbox = Q.find N.table ~params:(scalar number) inbox_projection
    ~where:(Q.equal N.occurrence_id (Q.param number))
let locked_inbox = Q.lock_key (Q.Key.unique N.occurrence_id) inbox_projection

let find_link table column = Q.find table ~params:(scalar number) (Q.field column)
    ~where:(Q.equal column (Q.param number))
let receipt = find_link T.Receipt.table T.Receipt.delivery_id
let report = find_link T.Request.table T.Request.occurrence_id
let indexed = find_link T.Index.table T.Index.delivery_id
let audited = find_link T.Audit.table T.Audit.delivery_id

type t = {notice_id:int64; delivery_id:int64; payload:string; delivered:bool}

let load_plan access occurrence_id ~operation_id ~job_id =
  let* rows = W.collect access plan occurrence_id in
  match rows with
  | [((id,parent), ((slot,ordinal), ((listener,lv), ((job,jv), ((key,original),None)))))]
    when id > 0L && parent = occurrence_id && key = operation_id && original = job_id &&
         slot = Int64.of_int (Event_plan.slot P.delivery) && ordinal = Int64.of_int (Event_plan.order P.delivery) &&
         listener = Event_plan.name P.delivery && lv = Int64.of_int (Event_plan.version P.delivery) &&
         job = K.name P.job && jv = Int64.of_int (K.version P.job) -> Ok id
  | _ -> Error Error.Invalid_data

let lookup ~lock_inbox access ~operation_id ~job_id =
  match K.parse_delivery_key operation_id with
  | Some (key, slot) when slot = Event_plan.slot P.delivery && K.accepts_key P.job operation_id && job_id > 0L ->
      let* occurrence = W.find_opt access occurrence (K.occurrence_text key) in
      (match occurrence with
       | Some ((occurrence_id,name), ((version,payload), (1L,1L)))
         when occurrence_id > 0L && name = Event_bootstrap.name P.event &&
              version = Int64.of_int (Event_bootstrap.version P.event) &&
              Option.is_some (Event_bootstrap.decode P.event payload) ->
           let* delivery_id = load_plan access occurrence_id ~operation_id ~job_id in
           (* The worker locks its target before the queue refreshes its lease.
              Maintenance only reads the inbox. Recipient marks are monotonic. *)
           let* row = if lock_inbox then W.lock access locked_inbox occurrence_id
             else W.find_opt access inbox occurrence_id in
           (match row with
            | Some ((notice_id,parent), ((link,content), (delivered,read)))
              when notice_id > 0L && parent = occurrence_id && link = delivery_id && content = payload ->
                let* projection = W.find_opt access report occurrence_id in
                let* index = W.find_opt access indexed delivery_id in
                let* audit = W.find_opt access audited delivery_id in
                if projection <> None || index <> None || audit <> None then Error Error.Invalid_data else
                let* linked = W.find_opt access receipt delivery_id in
                (match delivered, read, linked with
                 | None, None, None -> Ok {notice_id;delivery_id;payload;delivered=false}
                 | Some time, seen, Some id when id = delivery_id &&
                      Option.fold ~none:true ~some:(fun t -> Db_time.compare time t <= 0) seen ->
                     Ok {notice_id;delivery_id;payload;delivered=true}
                 | _ -> Error Error.Invalid_data)
            | _ -> Error Error.Invalid_data)
       | _ -> Error Error.Invalid_data)
  | _ -> Error Error.Invalid_data
