open Framework_db
module P = Postgres
module V = Framework_core.Validation
type t = { pool : P.pool }
type fenced = P.Unit_of_work.fenced_manager
type id = int64
type note = { id : id; body : string }
type cursor = (unit, string * int64) Query.Keyset.cursor
type page = { notes : note list; next : cursor option }
type create_input = Create of string
type update_input = Update of string
let of_pool pool = { pool }
let parse_id value =
  if String.length value = 0 || String.length value > 19 ||
     not (String.for_all (function '0'..'9' -> true | _ -> false) value) then Error "expected a positive decimal ID"
  else match Int64.of_string_opt value with Some n when n > 0L -> Ok n | _ -> Error "ID outside allowed range"
let id note = note.id
let id_string = Int64.to_string
let body note = note.body
let body_decoder value =
  if String.contains value '\000' then Error "NUL is not allowed" else V.string ~min_length:1 ~max_length:4096 value
let decode_create = V.decode (V.map (fun s -> Create s) (V.required "body" body_decoder))
let decode_update = V.decode (V.map (fun s -> Update s) (V.required "body" body_decoder))
let table = Query.table "notes"
let body_type = Sql_type.text ~max_bytes:4096 ()
let id_column = Query.column table "id" Sql_type.int64
let body_column = Query.column table "body" body_type
let row = Query.pair (Query.field id_column) (Query.field body_column)
let by_id = Query.equal id_column (Query.param Sql_type.int64)
let insert = Query.insert table ~params:(Sql_type.scalar body_type)
  [Query.set body_column (Query.param body_type)] ~returning:row
let select = Query.Read.find table ~params:(Sql_type.scalar Sql_type.int64) row ~where:by_id
let select_all = Query.select table ~params:Sql_type.unit row ~where:Query.all ~order_by:[Query.asc id_column] ~limit:50
let by_body = Query.Keyset.select ~params:Sql_type.unit row ~where:Query.all
  ~sort:body_column ~tie:(Query.Key.identity id_column) ~direction:Ascending ~size:16
let change = Query.update table ~params:(Sql_type.pair (Sql_type.scalar body_type) (Sql_type.scalar Sql_type.int64))
  [Query.set body_column (Query.left (Query.param body_type))]
  ~where:(Query.equal id_column (Query.right (Sql_type.scalar body_type) (Query.param Sql_type.int64)))
let remove = Query.delete table ~params:(Sql_type.scalar Sql_type.int64) ~where:by_id
let within ?work repo f = match work with None -> P.use repo.pool f | Some work -> P.in_work ~pool:repo.pool work f
let model (id, body) = {id; body}
let create ?work repo (Create body) = within ?work repo (fun session -> Result.map model (P.find session insert body))
let find ?work repo id = within ?work repo (fun session ->
  Result.map (Option.map model) (P.find_opt session (Query.Adapter.read_statement select) id))
let with_fences repo ~router ~system_identifier ~timeline =
  P.Unit_of_work.approve_fences (P.unit_of_work repo.pool) ~router ~system_identifier ~timeline
let run_fenced = P.Unit_of_work.run_fenced
let find_after route fence id =
  Result.map (Option.map model) (P.Unit_of_work.find_opt_after route fence select id)
let list ?work repo () = within ?work repo (fun session -> Result.map (List.map model) (P.collect session select_all ()))
let page ?work ?after repo () = within ?work repo (fun session ->
  Result.map (fun (result : _ Query.Keyset.page) -> {notes = List.map model result.items; next = result.next})
    (P.page ?after session by_body ()))
let update ?work repo id (Update body) = within ?work repo (fun session -> Result.map ((=) 1) (P.exec session change (body, id)))
let delete ?work repo id = within ?work repo (fun session -> Result.map ((=) 1) (P.exec session remove id))
