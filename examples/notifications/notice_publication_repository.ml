open Framework_db
module T = Notice_tables
module E = Demo_event_tables
module W = Postgres.Work
module S = Sql_type
module Q = Query
module N = Notice_capability
let ( let* ) = Result.bind
let ensure valid = if valid then Ok () else Error Error.Invalid_data
let n = S.int64
let typ = S.scalar
let fields a b = Q.pair (Q.field a) (Q.field b)
let first a = Q.left (Q.param a)
let second a b = Q.right (typ a) (Q.param b)
let pair a b = S.pair (typ a) (typ b)
let owner_rows = Q.select T.table ~params:(typ n) (Q.field T.id)
  ~where:(Q.equal T.recipient_id (Q.param n)) ~order_by:[Q.asc T.id] ~limit:65
let entry = Q.find T.table ~params:(pair n T.request_text)
  (Q.pair (fields T.public_id T.content) (Q.pair (fields T.occurrence_id T.delivery_id)
    (fields T.delivered_ms T.read_ms)))
  ~where:(Q.and_ (Q.equal T.recipient_id (first n)) (Q.equal T.request_id (second n T.request_text)))
let occurrence_key = Q.find E.Occurrence.table ~params:(typ n) (Q.field E.Occurrence.event_key)
  ~where:(Q.equal E.Occurrence.id (Q.param n))
let receipt = Q.find E.Receipt.table ~params:(typ n) (Q.field E.Receipt.delivery_id)
  ~where:(Q.equal E.Receipt.delivery_id (Q.param n))
let create =
  let owner = pair n n and link = pair n T.request_text and body = pair T.public_text T.content_text in
  let delivery p = Q.right owner (Q.left p) and payload p = Q.right owner (Q.right link p) in
  Q.insert T.table ~params:(S.pair owner (S.pair link body))
    [Q.set T.recipient_id (Q.left (first n)); Q.set T.occurrence_id (Q.left (second n n));
     Q.set T.delivery_id (delivery (first n)); Q.set T.request_id (delivery (second n T.request_text));
     Q.set T.public_id (payload (first T.public_text)); Q.set T.content (payload (second T.public_text T.content_text))]
    ~returning:(Q.field T.id)

type row = { public:N.id; content:N.content; occurrence_id:int64; delivery_id:int64;
             occurrence:Queue_declaration.occurrence_id; delivered:Db_time.t option; read:Db_time.t option }

let lookup access ~recipient_id ~request =
  let* found = W.find_opt access entry (recipient_id,N.request_id_to_string request) in
  match found with
  | None -> Ok None
  | Some ((wire,code),((occurrence_id,delivery_id),(delivered,read))) ->
      let* key = W.find_opt access occurrence_key occurrence_id in
      (match N.id_of_string wire,N.decode code,key with
       | Some public,Some content,Some key when occurrence_id > 0L && delivery_id > 0L ->
           let* occurrence = Result.map_error (fun _ -> Error.Invalid_data) (Queue_declaration.occurrence_id key) in
           Ok (Some {public;content;occurrence_id;delivery_id;occurrence;delivered;read})
       | _ -> Error Error.Invalid_data)

let count access ~recipient_id =
  let* rows = W.collect access owner_rows recipient_id in
  let length = List.length rows in
  let* () = ensure (length <= 64 && List.for_all (fun id -> id > 0L) rows) in
  Ok length

let evidence access row =
  let* found = W.find_opt access receipt row.delivery_id in
  match found,row.delivered,row.read with
  | None,None,None -> Ok false
  | Some id,Some at,read when id = row.delivery_id &&
      Option.fold ~none:true ~some:(fun value -> Db_time.compare at value <= 0) read -> Ok true
  | _ -> Error Error.Invalid_data

let record access ~recipient_id ~occurrence_id ~delivery_id ~request ~public ~content =
  let* id = W.find access create ((recipient_id,occurrence_id),
    ((delivery_id,N.request_id_to_string request),(N.id_to_string public,N.encode content))) in
  ensure (id > 0L)
