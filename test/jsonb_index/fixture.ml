open Framework_db
open Framework_migrate
module Q = Query
module S = Sql_type
module P = Postgres
module I = Schema.Jsonb_index
module J = Q.Jsonb

let table = Q.table "jsonb_records"
let id = Q.column table "id" S.int64
let document = S.jsonb ~max_bytes:128 ()
let details = Q.column table "details" document
let optional = Q.column table "optional_details" (S.option document)
let required_source = J.required details
let optional_source = J.optional optional
let required_index = I.make ~name:"jsonb_details_gin" ~opclass:Jsonb_ops required_source
let optional_index = I.make ~name:"jsonb_optional_gin" ~opclass:Jsonb_path_ops optional_source
let base = Migration.create ~version:"20261203000001" ~name:"create_jsonb_records"
  ~up:[Schema.create_table table [Schema.id "id"; Schema.column "details" document;
    Schema.column "optional_details" (S.option document)]]
  ~down:(Some [Schema.drop_table table])
let indexes = Migration.create ~version:"20261203000002" ~name:"index_jsonb_records"
  ~up:[I.add required_index; I.add optional_index]
  ~down:(Some [I.drop required_index; I.drop optional_index])
let base_manifest = Migration.manifest [base]
let full_manifest = Migration.manifest [base; indexes]

let search scalar predicate = Q.select table ~params:(S.scalar scalar) (Q.field id)
  ~where:predicate ~order_by:[Q.asc id] ~limit:1000
let key source = search S.json_key (J.has_key source (Q.param S.json_key))
let contains source = search document (J.contains source (Q.param document))
let contained_by source = search document (J.contained_by source (Q.param document))

let migrate run = Eio_main.run (fun env ->
  let config = Result.get_ok (P.Config.migration ~uri:(Sys.getenv "FRAMEWORK_TEST_MIGRATION_URI") ()) in
  match run ~stdenv:(env :> Caqti_eio.stdenv) config with
  | Ok _ -> ()
  | Error error -> failwith (Migrator.message error))

let run_queries () = Eio_main.run (fun env ->
  let config = Result.get_ok (P.Config.runtime ~uri:(Sys.getenv "FRAMEWORK_TEST_APP_URI") ()) in
  Result.get_ok (P.with_connection ~stdenv:(env :> Caqti_eio.stdenv) config (fun session ->
    let key_value value = Result.get_ok (Jsonb.key_of_string value) in
    let value value = Result.get_ok (Jsonb.of_string value) in
    let check query input expected = assert (P.collect session query input = Ok expected) in
    check (key required_source) (key_value "rare'key") [1L;2L];
    check (key optional_source) (key_value "rare'key") [3L;4L];
    check (key required_source) (key_value "missing?") [];
    check (contains required_source) (value {|{"rare'key":"value"}|}) [1L];
    check (contains optional_source) (value {|{"rare'key":"value"}|}) [3L];
    check (contained_by optional_source) (value {|{"rare'key":"value","extra":true}|}) [3L];
    Ok ())))

let () = match Sys.argv.(1) with
  | "base" -> migrate (fun ~stdenv config -> Migrator.up ~stdenv config base_manifest)
  | "up" -> migrate (fun ~stdenv config -> Migrator.up ~stdenv config full_manifest)
  | "rollback" -> migrate (fun ~stdenv config -> Migrator.rollback ~steps:1 ~stdenv config full_manifest)
  | "add" -> print_endline (Schema.sql (I.add required_index))
  | "drop" -> print_endline (Schema.sql (I.drop required_index))
  | "key" -> print_endline (Q.sql (key required_source))
  | "contains" -> print_endline (Q.sql (contains required_source))
  | "path" -> print_endline (Q.sql (contains optional_source))
  | "run" -> run_queries ()
  | _ -> invalid_arg "unknown JSONB index fixture command"
