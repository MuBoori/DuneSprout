open Framework_db
module F = Fixture_session
module P = Postgres

(* This deployment writes the new field during expansion. Its optional and
   required read projections match the schemas on either side of contraction. *)
let table = Query.table "rolling_records"
let id = Query.column table "id" Sql_type.int64
let text = Sql_type.text ~max_bytes:32 ()
let body = Query.column table "body" text
let optional_label = Query.column table "label" (Sql_type.option text)
let label = Query.column table "label" text
let insert = Query.insert table ~params:(Sql_type.pair (Sql_type.scalar text) (Sql_type.scalar text))
  [Query.set body (Query.left (Query.param text));
   Query.set label (Query.right (Sql_type.scalar text) (Query.param text))]
  ~returning:(Query.field id)
let rows column = Query.select table ~params:Sql_type.unit (Query.pair (Query.field body) (Query.field column))
  ~where:Query.all ~order_by:[Query.asc id] ~limit:16

let () = F.run ~user:"framework_roll_current" @@ fun session ->
  let write value = F.written (P.find session insert (value, "current")) in
  let emit show records =
    F.emit (String.concat " " (List.map (fun (body, value) -> body ^ "=" ^ show value) records)) in
  function
  | "expanded" -> write "current-expanded"
  | "overlap" -> write "current-overlap"
  | "contracted" -> write "current-contracted"
  | "read-optional" -> emit (Option.value ~default:"null") (Result.get_ok (P.collect session (rows optional_label) ()))
  | "read-required" -> emit Fun.id (Result.get_ok (P.collect session (rows label) ()))
  | _ -> invalid_arg "invalid current command"
