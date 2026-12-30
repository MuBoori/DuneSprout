open Framework_db

let checked = function Ok value -> value | Error e -> failwith (Error.message e)
let test_connection env =
  let config = checked (Postgres.Config.runtime ~uri:(Sys.getenv "FRAMEWORK_TEST_APP_URI") ()) in
  let table = Query.table "encoding_probe" in
  let text = Sql_type.text ~max_bytes:16 () in
  let field name = Query.field (Query.column table name text) in
  let query = Query.find table ~params:Sql_type.unit
    (Query.pair (field "encoding") (field "label")) ~where:Query.all in
  checked (Postgres.with_pool ~stdenv:(env :> Caqti_eio.stdenv) config (fun pool ->
    let found = Postgres.use pool (fun session -> Postgres.find_opt session query ()) in
    assert (found = Ok (Some ("UTF8","Ã©")));
    Ok ()))

let test_legacy env =
  let config = checked (Postgres.Config.runtime ~uri:(Sys.getenv "FRAMEWORK_LEGACY_TEST_URI") ()) in
  let table = Query.table "legacy_text" in
  let text = Sql_type.text ~max_bytes:16 () in
  let content = Query.column table "content" text in
  let find = Query.find table ~params:Sql_type.unit (Query.field content) ~where:Query.all in
  let insert = Query.insert table ~params:(Sql_type.scalar text)
    [Query.set content (Query.param text)] ~returning:(Query.field content) in
  checked (Postgres.with_pool ~stdenv:(env :> Caqti_eio.stdenv) config (fun pool ->
    assert (Postgres.use pool (fun session -> Postgres.find_opt session find ()) = Error Error.Invalid_data);
    assert (Postgres.use pool (fun session -> Postgres.find session insert "\xc0\xaf") = Error Error.Invalid_data);
    Ok ()))

let () = Eio_main.run @@ fun env ->
  match Array.to_list Sys.argv with
  | [_] -> test_connection env
  | [_;"legacy"] -> test_legacy env
  | _ -> invalid_arg "unexpected fixture arguments"
