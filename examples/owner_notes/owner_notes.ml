open Framework_db
module Q = Query
module S = Sql_type
module W = Postgres.Work
module G = Account_service.Recipient
let ( let* ) = Result.bind

type body = Body of string
type note = {id:int64; revision:int64; body:string}
type key = {id:int64; revision:int64}

let max_body_bytes = 160

let body value =
  if String.length value <= max_body_bytes && String.trim value <> "" && String.is_valid_utf_8 value &&
     String.for_all (fun c -> Char.code c >= 32 && c <> '\x7f') value
  then Some (Body value) else None

let positive s =
  match Int64.of_string_opt s with
  | Some value when value > 0L && Int64.to_string value = s -> Some value
  | _ -> None
let key ~id ~revision = match positive id,positive revision with
  | Some id,Some revision -> Some {id;revision}
  | _ -> None

let next_revision revision =
  if revision < Int64.max_int then Some (Int64.succ revision) else None
let can_update (note : note) = Option.is_some (next_revision note.revision)

let table = Q.table "fw_owner_notes"
let n = S.int64
let text = S.text ~max_bytes:max_body_bytes ()
let scalar = S.scalar
let id = Q.column table "id" n
let owner = Q.column table "owner_id" n
let revision = Q.column table "revision" n
let contents = Q.column table "body" text
let owner_only = Q.equal owner (Q.param n)
let exact owner_id note_id expected = Q.and_ (Q.equal owner owner_id)
  (Q.and_ (Q.equal id note_id) (Q.equal revision expected))
let select = Q.select table ~params:(scalar n)
  (Q.pair (Q.field id) (Q.pair (Q.field revision) (Q.field contents)))
  ~where:owner_only ~order_by:[Q.asc id] ~limit:10
let count = Q.count table ~params:(scalar n) ~where:owner_only
let insert = Q.Params.(build (n @: n @: last text)) @@ fun params owner_id initial body ->
  Q.insert table ~params [Q.set owner owner_id; Q.set revision initial; Q.set contents body]
    ~returning:(Q.field id)
let delete = Q.Params.(build (n @: n @: last n)) @@ fun params owner_id note_id expected ->
  Q.delete table ~params ~where:(exact owner_id note_id expected)
let replace = Q.Params.(build (n @: n @: n @: n @: last text)) @@
  fun params owner_id note_id expected next body ->
    Q.update table ~params [Q.set revision next; Q.set contents body]
      ~where:(exact owner_id note_id expected)

let operation = G.access_owned

let list ~pool grant = operation ~pool grant (fun access owner ->
  let* rows = W.collect access select owner in
  let decode (id,(revision,text)) = match body text with
    | Some (Body body) when id > 0L && revision > 0L -> Ok {id;revision;body}
    | _ -> Error Error.Invalid_data in
  let rec notes acc = function
    | [] -> Ok (List.rev acc)
    | item :: rest -> let* row = decode item in notes (row::acc) rest in
  notes [] rows)

let create ~pool grant (Body body) = operation ~pool grant (fun access owner ->
  (* Recipient authorization holds the transaction's account lock through commit. *)
  let* size = W.find access count owner in
  if size >= 10L then Error Error.Conflict
  else let* id = W.find access insert (owner,(1L,body)) in
    if id > 0L then Ok () else Error Error.Invalid_data)

let changed = function
  | 0 -> Error Error.Not_found
  | 1 -> Ok ()
  | _ -> Error Error.Invalid_data
let update ~pool grant key (Body body) = operation ~pool grant (fun access owner ->
  match next_revision key.revision with
  | None -> Error Error.Not_found
  | Some next ->
    let* rows = W.exec access replace (owner,(key.id,(key.revision,(next,body)))) in
    changed rows)
let remove ~pool grant key = operation ~pool grant (fun access owner ->
  let* rows = W.exec access delete (owner,(key.id,key.revision)) in
  changed rows)
