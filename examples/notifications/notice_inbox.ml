open Framework_db
module T = Notice_tables
module C = Notice_capability
module Q = Query
module S = Sql_type
module W = Postgres.Work
module O = Demo_event_tables.Occurrence
module D = Demo_event_tables.Delivery
let ( let* ) = Result.bind

let identity = S.pair (S.scalar S.int64) (S.scalar T.public_text)
let owner param = Q.equal T.recipient_id param
let by_identity account id = Q.and_ (owner account) (Q.equal T.public_id id)
let account = Q.left (Q.param S.int64)
let public_id = Q.right (S.scalar S.int64) (Q.param T.public_text)
let fields left right = Q.pair (Q.field left) (Q.field right)
let projection = Q.pair (fields T.public_id T.content) (Q.pair (fields T.occurrence_id T.delivery_id) (fields T.delivered_ms T.read_ms))
let page_rows = Q.select T.table ~params:(S.scalar S.int64) projection ~where:(owner (Q.param S.int64))
  ~order_by:[Q.desc T.id] ~limit:65
let delivered_pages = Q.Pagination.select ~params:(S.scalar S.int64) projection
  ~where:(Q.and_ (owner (Q.param S.int64)) (Q.is_not_null T.delivered_ms))
  ~sort:T.id ~tie:(Q.Key.identity T.id) ~direction:Descending
let one = Q.find T.table ~params:identity projection ~where:(by_identity account public_id)
let receipt = Demo_event_tables.Receipt.delivery_id
let receipt_row = Q.find Demo_event_tables.Receipt.table ~params:(S.scalar S.int64)
  (Q.field receipt) ~where:(Q.equal receipt (Q.param S.int64))

let delivery_row = Q.find D.table ~params:(S.scalar S.int64)
  (Q.pair (fields D.occurrence_id D.op_key) (Q.pair (fields D.slot D.ordinal)
     (Q.pair (fields D.listener_name D.listener_version) (fields D.job_name D.job_version))))
  ~where:(Q.equal D.id (Q.param S.int64))
let occurrence_row = Q.find O.table ~params:(S.scalar S.int64)
  (Q.pair (fields O.event_key O.payload)
     (Q.pair (fields O.event_name O.event_version) (fields O.plan_version O.plan_count)))
  ~where:(Q.equal O.id (Q.param S.int64))

type delivered = { item:C.item; occurrence:int64; delivery:int64; time:Db_time.t }
let decode ((public,code),((occurrence,delivery),(delivered,read))) =
  match C.id_of_string public, C.decode code with
  | Some id, Some content when occurrence > 0L && delivery > 0L ->
      (match delivered, read with
       | None, None -> Ok None
       | Some time, None -> Ok (Some {item={id;content;state=Unread};occurrence;delivery;time})
       | Some time, Some read when Db_time.compare time read <= 0 ->
           Ok (Some {item={id;content;state=Read};occurrence;delivery;time})
       | _ -> Error Error.Invalid_data)
  | _ -> Error Error.Invalid_data

let verify access row =
  let* event = W.find_opt access occurrence_row row.occurrence in
  let* delivery = W.find_opt access delivery_row row.delivery in
  match event, delivery with
  | Some ((key,code),(("demo.account_notice_requested",1L),(1L,1L))),
    Some ((occurrence,op_key),((0L,0L),(("demo.deliver_inbox_notice",1L),("demo.deliver_inbox_notice",1L))))
    when occurrence = row.occurrence && C.encode row.item.content = code ->
      (match Queue_declaration.occurrence_id key with
       | Ok key when Queue_declaration.delivery_key key ~slot:0 = Some op_key ->
           let* confirmed = W.find_opt access receipt_row row.delivery in
           if confirmed = Some row.delivery then Ok row.item else Error Error.Invalid_data
       | _ -> Error Error.Invalid_data)
  | _ -> Error Error.Invalid_data

let lookup access recipient_id id =
  if recipient_id <= 0L then Error Error.Invalid_data else
  let* row = W.find_opt access one (recipient_id,C.id_to_string id) in
  match row with None -> Ok None | Some row -> decode row

let get access ~recipient_id id =
  let* row = lookup access recipient_id id in
  match row with None -> Ok None | Some row -> Result.map Option.some (verify access row)

let numbered access ~recipient_id request =
  if recipient_id <= 0L then Error Error.Invalid_data else
  let* page = W.simple_paginate access delivered_pages recipient_id request in
  Q.Pagination.map (fun raw ->
    let* row = decode raw in
    match row with None -> Error Error.Invalid_data | Some row -> verify access row) page

let matches filter state = match filter,state with
  | C.All,_ | Unread_only,C.Unread | Read_only,C.Read -> true
  | _ -> false

let list access ~recipient_id filter ~before ~limit =
  if recipient_id <= 0L || limit < 1 || limit > 16 then Error Error.Invalid_data else
  let* rows = W.collect access page_rows recipient_id in
  if List.compare_length_with rows 64 > 0 then Error Error.Invalid_data else
  let rec scan before left items = function
    | [] -> Ok C.{items=List.rev items;next=None}
    | raw :: rest ->
        let* decoded = decode raw in
        match decoded with
        | None -> scan before left items rest
        | Some row ->
            match before with
            | Some anchor when anchor = row.item.id ->
                let* _ = verify access row in scan None left items rest
            | Some _ -> scan before left items rest
            | None when not (matches filter row.item.state) -> scan None left items rest
            | None when left=0 ->
                let* _ = verify access row in
                (match items with
                 | last :: _ -> Ok C.{items=List.rev items;next=Some last.id}
                 | [] -> Error Error.Invalid_data)
            | None ->
                let* item = verify access row in
                scan None (left-1) (item::items) rest in
  scan before limit [] rows

let mark =
  let stamps = S.pair (S.scalar T.read_time) (S.scalar T.read_time) in
  let stamp f = Q.right identity f in
  Q.update T.table ~params:(S.pair identity (S.pair stamps (S.scalar T.read_time)))
    [Q.set T.read_ms (stamp (Q.left (Q.left (Q.param T.read_time))))]
    ~where:(Q.and_ (by_identity (Q.left account) (Q.left public_id))
      (Q.and_ (Q.equal T.delivered_ms (stamp (Q.left (Q.right (S.scalar T.read_time) (Q.param T.read_time)))))
         (Q.equal T.read_ms (stamp (Q.right stamps (Q.param T.read_time))))))

let mark_read access ~recipient_id id =
  let* row = lookup access recipient_id id in
  match row with
  | None -> Ok ()
  | Some row ->
      let* item = verify access row in
      match item.state with
      | Read -> Ok ()
      | Unread ->
          let* now = W.wall_now access in
          let time = if Db_time.compare now row.time < 0 then row.time else now in
          let* changed = W.exec access mark
            ((recipient_id,C.id_to_string id),((Some time,Some row.time),None)) in
          if changed = 1 then Ok () else
          let* current = get access ~recipient_id id in
          match current with Some {state=Read;_} -> Ok () | _ -> Error Error.Invalid_data
