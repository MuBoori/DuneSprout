module M = Framework_migrate.Migration
let () = Eio_main.run @@ fun env ->
  let uri = Sys.getenv "FRAMEWORK_TEST_MIGRATION_URI" in
  let config = Result.get_ok (Framework_db.Postgres.Config.migration ~uri ()) in
  let prior = M.entries Demo_data.App_migrations.manifest in
  let migration = M20261204040000_create_notification_inbox.migration in
  let extra = [M20261204035959_add_recipient_session_lock.migration;migration] in
  let pending = List.filter (fun m -> not (List.exists (fun entry -> M.version entry = M.version m) prior)) extra in
  let manifest = M.manifest (prior @ pending) in
  match Framework_migrate.Migrator.up ~stdenv:(env :> Caqti_eio.stdenv) config manifest with
  | Ok _ -> print_endline (M.checksum migration)
  | Error _ -> failwith "Notification fixture migration failed"
