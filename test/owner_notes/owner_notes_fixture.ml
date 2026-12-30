module Pg = Framework_db.Postgres
let ok = Result.get_ok

let () = Eio_main.run @@ fun env ->
  if Sys.getenv_opt "FRAMEWORK_ENV" <> Some "test" then invalid_arg "owned notes fixture only";
  let stdenv = (env :> Caqti_eio.stdenv) and domain_mgr = Eio.Stdenv.domain_mgr env in
  let local user variable = ok (Pg.Config.local_runtime ~user ~uri:(Sys.getenv variable) ()) in
  match Sys.argv.(1) with
  | ("preview" | "migrate") as command ->
      let module M = Framework_migrate.Migration in
      let manifest = M.manifest (M.entries Demo_data.App_migrations.manifest @
        [M20261205020000_create_owner_notes.migration]) in
      let config = ok (Pg.Config.migration ~uri:(Sys.getenv "FRAMEWORK_TEST_MIGRATION_URI") ()) in
      let module Runner = Framework_migrate.Migrator in
      let steps = if command = "preview" then ok (Runner.pretend ~stdenv config manifest Runner.Apply)
        else ok (Runner.up ~stdenv config manifest) in
      (match steps with
      | [{Runner.version="20261205020000";direction=Runner.Up;_}] -> ()
      | _ -> failwith "expected one reviewed private notes migration")
  | "routes" | "serve" ->
      let login = local "framework_account" "FRAMEWORK_ACCOUNTS_DATABASE_URL" in
      let notes = local "framework_owner_notes" "FRAMEWORK_TEST_OWNER_NOTES_URI" in
      ok (Pg.with_pool ~stdenv notes (fun pool ->
        ok (Account_bootstrap.with_live ~stdenv ~domain_mgr ~config:login (fun live ->
          let select () response = response in
          let routes = ok (Account_browser.routes_with ~live:(Some live) ~select
            ~extend:(Owner_notes_browser.routes ~pool:(Some pool) ~select)) in
          let app = ok (Framework_http.Http.create routes) in
          if Sys.argv.(1) = "routes" then (
            ignore (Demo_cli.Cli_output.routes ~json:true (Ok app)); Ok ())
          else Eio.Switch.run @@ fun sw ->
          ignore (ok (Framework_http_bootstrap.run ~sw ~net:(Eio.Stdenv.net env)
            ~clock:(Eio.Stdenv.mono_clock env) ~port:0
            ~on_listening:(fun port -> Printf.printf "LISTENING 127.0.0.1:%d\n%!" port) app));
          Ok ()));
        Ok ()))
  | _ -> invalid_arg "unknown notes fixture command"
