open Framework_db
module T = Demo_event_tables
module Q = Query
module W = Postgres.Work
module D = Queue_declaration
module P = Demo_report_plan
module O = T.Occurrence
module I = T.Delivery
let ( let* ) = Result.bind
let scalar = Sql_type.scalar
let number = Sql_type.int64
let fields a b = Q.pair (Q.field a) (Q.field b)

let occurrence = Q.find O.table ~params:(scalar T.event_key)
    (Q.pair (fields O.id O.event_key)
       (Q.pair (fields O.event_name O.event_version)
          (Q.pair (Q.field O.payload) (fields O.plan_version O.plan_count))))
    ~where:(Q.equal O.event_key (Q.param T.event_key))
let request = Q.find T.Request.table ~params:(scalar number)
    (fields T.Request.id T.Request.occurrence_id)
    ~where:(Q.equal T.Request.occurrence_id (Q.param number))
let deliveries = Q.select I.table ~params:(scalar number)
    (Q.pair (fields I.id I.occurrence_id)
       (Q.pair (fields I.slot I.ordinal)
          (Q.pair (fields I.listener_name I.listener_version)
             (Q.pair (fields I.job_name I.job_version)
                (Q.pair (fields I.op_key I.original_job_id) (Q.field I.pruned_job_id))))))
    ~where:(Q.equal I.occurrence_id (Q.param number)) ~order_by:[Q.asc I.ordinal] ~limit:3

type delivery = {
  id:int64; occurrence:int64; slot:int64; ordinal:int64;
  listener:string; listener_version:int64; job:string; job_version:int64;
  key:string; original:int64; marker:int64 option;
}
let delivery ((id,occurrence),((slot,ordinal),((listener,listener_version),
                ((job,job_version),((key,original),marker))))) =
  {id;occurrence;slot;ordinal;listener;listener_version;job;job_version;key;original;marker}

(* Retained plan format 1 fixes these two listener identities and ordinals.
   Validating historical work does not enumerate the current publication plan. *)
let valid_delivery occurrence_id occurrence_key ~slot ~listener job row =
  row.id > 0L && row.original > 0L && row.occurrence = occurrence_id &&
  row.slot = Int64.of_int slot && row.ordinal = Int64.of_int slot &&
  row.listener = listener && row.listener_version = 1L &&
  row.job = D.name job && row.job_version = Int64.of_int (D.version job) &&
  D.delivery_key occurrence_key ~slot = Some row.key && D.accepts_key job row.key &&
  (row.marker = None || row.marker = Some row.original)

type t = {delivery_id:int64; report_id:int64; payload:string; present:bool}
let lookup access ~slot ~job ~operation_id ~job_id =
  match D.parse_delivery_key operation_id with
  | Some (key, key_slot) when key_slot = slot && D.accepts_key job operation_id && job_id > 0L ->
      let key_text = D.occurrence_text key in
      let* event = W.find_opt access occurrence key_text in
      (match event with
       | Some ((occurrence_id,stored_key),((name,version),(payload,(1L,2L))))
         when occurrence_id > 0L && stored_key = key_text &&
              name = Event_bootstrap.name P.event && version = Int64.of_int (Event_bootstrap.version P.event) &&
              Option.is_some (P.decode payload) ->
           let* report = W.find_opt access request occurrence_id in
           let* plan = W.collect access deliveries occurrence_id in
           let plan = List.map delivery plan in
           (match report, plan with
            | Some (report_id,parent), [first;second] when report_id > 0L && parent = occurrence_id &&
                 first.id <> second.id && first.original <> second.original &&
                 valid_delivery occurrence_id key ~slot:0 ~listener:"demo.index_report" P.index_job first &&
                 valid_delivery occurrence_id key ~slot:1 ~listener:"demo.audit_report" P.audit_job second ->
                (match List.find_opt (fun row -> row.slot = Int64.of_int slot) plan with
                 | Some row when row.key = operation_id && row.original = job_id && row.marker = None &&
                     row.job = D.name job && row.job_version = Int64.of_int (D.version job) ->
                     let* present = Demo_event_evidence.observe_effect access ~slot ~delivery_id:row.id ~report_id in
                     Ok {delivery_id=row.id; report_id; payload; present}
                 | _ -> Error Error.Invalid_data)
            | _ -> Error Error.Invalid_data)
       | _ -> Error Error.Invalid_data)
  | _ -> Error Error.Invalid_data
