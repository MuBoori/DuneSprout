module Limit = Framework_rate_limit.Account
module Pg = Framework_db.Postgres
module Recipient = Account_service.Recipient
let ok = Result.get_ok
let policy = ok (Limit.policy ~name:"account.notes.read" ~limit:2 ~window_seconds:15)
let capacity = 2

let () = Eio_main.run @@ fun env ->
  if Sys.getenv_opt "FRAMEWORK_ENV" <> Some "test" then invalid_arg "owned limiter fixture only";
  let stdenv = (env :> Caqti_eio.stdenv) and domain_mgr = Eio.Stdenv.domain_mgr env in
  let route_registry ~pool ~live ~limit =
    let select () response = response in
    let extend = match limit with
      | None -> Owner_notes_browser.routes
      | Some store ->
          let limit = ok (Recipient.read_admission ~policy (Limit.admit store)) in
          Owner_notes_browser.routes_with_read_admission limit in
    ok (Framework_http.Http.create
      (ok (Account_browser.routes_with ~live ~select ~extend:(extend ~pool ~select)))) in
  let limited = Array.length Sys.argv > 2 && Sys.argv.(2) = "--limited" in
  match Sys.argv.(1) with
  | "migrate" ->
      let module M = Framework_migrate.Migration in
      let up,down = ok (Limit.schema ~capacity ~policies:[policy]) in
      let peer = ok (Framework_rate_limit.policy ~name:"account.notes.read" ~limit:2 ~window_seconds:15) in
      let peer_rejects_account = Framework_rate_limit.schema ~capacity ~policies:[policy] in
      let account_rejects_peer = Limit.schema ~capacity ~policies:[peer] in
      assert (peer_rejects_account = Error Framework_db.Error.Invalid_config);
      assert (account_rejects_peer = Error Framework_db.Error.Invalid_config);
      let limiter = M.create ~version:"20261207000001" ~name:"create_account_rate_limit"
        ~up ~down:(Some down) in
      let manifest = M.manifest (M.entries Demo_data.App_migrations.manifest @
        [M20261205020000_create_owner_notes.migration;limiter]) in
      let config = ok (Pg.Config.migration ~uri:(Sys.getenv "FRAMEWORK_TEST_MIGRATION_URI") ()) in
      ignore (ok (Framework_migrate.Migrator.up ~stdenv config manifest))
  | "routes" ->
      let app = route_registry ~pool:None ~live:None ~limit:(if limited then Some None else None) in
      ignore (Cli_output.routes ~json:true (Ok app))
  | "serve" ->
      let local user variable = ok (Pg.Config.local_runtime ~user ~uri:(Sys.getenv variable) ()) in
      let login = local "framework_account" "FRAMEWORK_ACCOUNTS_DATABASE_URL" in
      let notes = local "framework_owner_notes" "FRAMEWORK_TEST_OWNER_NOTES_URI" in
      let with_limit run =
        if limited then
          Limit.with_postgres ~stdenv ~uri:(Sys.getenv "FRAMEWORK_ACCOUNT_LIMIT_DATABASE_URL") ~capacity
            (fun store -> run (Some (Some store)))
        else run None in
      ignore (ok (with_limit (fun limit ->
        Pg.with_pool ~stdenv notes (fun pool ->
          ok (Account_bootstrap.with_live ~stdenv ~domain_mgr ~config:login (fun live ->
            let app = route_registry ~pool:(Some pool) ~live:(Some live) ~limit in
            Eio.Switch.run @@ fun sw ->
            ignore (ok (Framework_http_bootstrap.run ~sw ~net:(Eio.Stdenv.net env)
              ~clock:(Eio.Stdenv.mono_clock env) ~port:0
              ~on_listening:(fun port -> Printf.printf "LISTENING 127.0.0.1:%d\n%!" port) app));
            Ok ()));
          Ok ()))))
  | _ -> invalid_arg "unknown limiter fixture command"
