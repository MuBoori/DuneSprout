open Framework_db
module P = Postgres
module D = Framework_core.Domain_validation
module J = Framework_core.Structured_json

let offered = Query.table "batch_visible_options"
let id = Query.column offered "id" Sql_type.int64
let lookup = Query.find offered ~params:(Sql_type.scalar Sql_type.int64)
    (Query.field id) ~where:(Query.equal id (Query.param Sql_type.int64))

let fields = J.required "id" (J.int64 ~min:1L ~max:Int64.max_int)
let rule = D.on_field ~field:"id" ~code:D.Ineligible (fun ~context:pool id ->
  P.use pool (fun session -> P.find_opt session lookup id))
let validate = D.for_json_array ~min_items:1 ~max_items:8 ~distinct:Int64.compare fields rule

let () = Eio_main.run @@ fun env ->
  let stdenv = (env :> Caqti_eio.stdenv) in
  let config = Result.get_ok (P.Config.runtime ~uri:(Sys.getenv "FRAMEWORK_TEST_APP_URI") ()) in
  let wire = read_line () in
  Result.get_ok (P.with_pool ~stdenv config (fun pool ->
    (match validate ~context:pool wire with
     | Ok values -> List.map Int64.to_string values |> String.concat "," |> print_endline
     | Error (D.Invalid_input _) -> print_endline "invalid input"
     | Error (D.Check_failed _) -> print_endline "lookup unavailable"
     | Error (D.Invalid_domain {path=[J.Index index; J.Field "id"];code=D.Ineligible;_}) ->
         Printf.printf "ineligible %d\n" index
     | Error (D.Invalid_domain _) -> failwith "unexpected validation path");
    Ok ()))
