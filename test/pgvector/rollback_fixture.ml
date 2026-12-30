open Framework_db
open Framework_migrate

let checked = function Ok value -> value | Error error -> failwith (Error.message error)
let migration_result = function Ok value -> value | Error error -> failwith (Migrator.message error)
let table = Query.table "vector_migration_entries"
let key = Query.Key.identity (Query.column table "id" Sql_type.int64)
let vector = Framework_db_vector.column ~key ~name:"embedding" ~dimensions:3
let second = Framework_db_vector.column ~key ~name:"other_embedding" ~dimensions:3
let defined name up down version = Migration.create ~name ~up ~down ~version
let schema = defined "vector_entries"
  [Schema.create_table table [Schema.key_column key;Schema.Vector.column vector;Schema.Vector.column second]]
  (Some [Schema.drop_table table]) "20261205000001"
let index = defined "vector_hnsw"
  [Schema.Vector.hnsw ~name:"vector_entries_l2" ~metric:L2 vector]
  (Some [Schema.Vector.drop_hnsw ~name:"vector_entries_l2" ~metric:L2 vector]) "20261205000002"
let manifest = Migration.manifest [schema;index]
let () = Eio_main.run @@ fun env ->
  let stdenv = (env :> Caqti_eio.stdenv) in
  let config = checked (Postgres.Config.migration ~statement_timeout_ms:12000 ~lock_timeout_ms:7000
    ~uri:(Sys.getenv "FRAMEWORK_TEST_MIGRATION_URI") ()) in
  match Sys.argv.(1) with
  | "apply" -> ignore (migration_result (Migrator.up ~stdenv config manifest))
  | "rollback" -> ignore (migration_result (Migrator.rollback ~stdenv config ~steps:1 manifest))
  | "blocked" ->
      (match Migrator.rollback ~stdenv config ~steps:1 manifest with
       | Error (Migrator.Database _) -> ()
       | _ -> failwith "expected restrictive HNSW rollback refusal")
  | _ -> invalid_arg "fixture action"
