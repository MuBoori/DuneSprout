open Framework_db
let print = List.iter (fun a -> print_endline (Schema.sql a ^ ";"))
let () =
  if Sys.argv.(1)="dummy-record" then Eio_main.run (fun env ->
    let module P = Framework_crypto.Password in
    let record = Result.get_ok (Framework_crypto_bootstrap.with_runtime
      ~domain_mgr:(Eio.Stdenv.domain_mgr env) ~workers:1 ~max_waiting:1 (fun runtime ->
        Result.bind (P.input "owned shared fixture") (P.hash runtime))) in
    print_endline (Framework_crypto_persistence.Password.record_to_string record))
  else if Sys.argv.(1)="vector-provision" then
    print (Schema.Vector.provision (Shared_table.vector_approval ()) @
      List.map (fun login -> Schema.Vector.grant_usage ~login)
        ["framework_migrator";"framework_tenant_shared"])
  else if Sys.argv.(1)="vector-tables" then print Shared_table.vector_actions
  else if Sys.argv.(1)="partition-protect" then
    print (Schema.Shared_tenant_v1.protect Shared_table.partition_layout)
  else if Sys.argv.(1)="partition-grants" then
    print (Schema.Shared_tenant_v1.grants Shared_table.partition_layout)
  else if Sys.argv.(1)="grants" then print
    (Schema.Shared_tenant_v1.provision @ Schema.Shared_tenant_v1.grants Shared_table.layout @
     Schema.Shared_tenant_v1.grants Shared_table.other_layout @ Schema.Shared_tenant_v1.grants Shared_table.upsert_layout @ [Schema.Model_v1.read_grant ~login:"framework_tenant_shared" Shared_table.history] @ Related_tables.grants @
     Schema.Shared_tenant_v1.soft_delete_grants Shared_table.soft_layout Shared_table.soft_history)
  else Eio_main.run @@ fun env ->
    let config = Result.get_ok (Postgres.Config.migration ~statement_timeout_ms:15000 ~lock_timeout_ms:5000 ~uri:(Sys.getenv "FRAMEWORK_TEST_MIGRATION_URI") ()) in
    let module M = Framework_migrate.Migration in
    let manifest = M.manifest (M.entries Demo_data.App_migrations.manifest @ [Shared_table.migration; Shared_table.upsert_migration]) in
    ignore (Result.get_ok (Framework_migrate.Migrator.up ~stdenv:(env :> Caqti_eio.stdenv) config manifest))
