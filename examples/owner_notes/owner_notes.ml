open Framework_db
module Q = Query
module S = Sql_type
module W = Postgres.Work
module G = Account_service.Recipient
let ( let* ) = Result.bind

type body = Body of string
type note = {id:int64; revision:int64; body:string}
type key = {id:int64; revision:int64}

let body value =
  if String.length value <= 160 && String.trim value <> "" && String.is_valid_utf_8 value &&
     String.for_all (fun c -> Char.code c >= 32 && c <> '\x7f') value
  then Some (Body value) else None

let positive s =
  match Int64.of_string_opt s with
  | Some value when value > 0L && Int64.to_string value = s -> Some value
  | _ -> None
let key ~id ~revision = match positive id,positive revision with
  | Some id,Some revision -> Some {id;revision}
  | _ -> None

let table = Q.table "fw_owner_notes"
let n = S.int64
let text = S.text ~max_bytes:160 ()
let scalar = S.scalar
let id = Q.column table "id" n
let owner = Q.column table "owner_id" n
let revision = Q.column table "revision" n
let contents = Q.column table "body" text
let owner_only = Q.equal owner (Q.param n)
let own () = Q.equal owner (Q.left (Q.param n))
let params rest = S.pair (scalar n) rest
let inside param = Q.right (scalar n) param
let keys = S.pair (scalar n) (scalar n)
let exact id_value revision_value = Q.and_ (own ())
  (Q.and_ (Q.equal id id_value) (Q.equal revision revision_value))
let select = Q.select table ~params:(scalar n)
  (Q.pair (Q.field id) (Q.pair (Q.field revision) (Q.field contents)))
  ~where:owner_only ~order_by:[Q.asc id] ~limit:10
let count = Q.count table ~params:(scalar n) ~where:owner_only
let insert = Q.insert table ~params:(params (S.pair (scalar n) (scalar text))) [
  Q.set owner (Q.left (Q.param n));
  Q.set revision (inside (Q.left (Q.param n)));
  Q.set contents (inside (Q.right (scalar n) (Q.param text)));
] ~returning:(Q.field id)
let delete = Q.delete table ~params:(params keys)
  ~where:(exact (inside (Q.left (Q.param n))) (inside (Q.right (scalar n) (Q.param n))))
let replace =
  let data = S.pair (scalar n) (scalar text) in
  let selector param = inside (Q.left param) in
  let values param = inside (Q.right keys param) in
  Q.update table ~params:(params (S.pair keys data)) [
    Q.set revision (values (Q.left (Q.param n)));
    Q.set contents (values (Q.right (scalar n) (Q.param text)));
  ] ~where:(exact (selector (Q.left (Q.param n))) (selector (Q.right (scalar n) (Q.param n))))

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
  if key.revision = Int64.max_int then Error Error.Not_found
  else
    let* rows = W.exec access replace (owner,((key.id,key.revision),(Int64.succ key.revision,body))) in
    changed rows)
let remove ~pool grant key = operation ~pool grant (fun access owner ->
  let* rows = W.exec access delete (owner,(key.id,key.revision)) in
  changed rows)
