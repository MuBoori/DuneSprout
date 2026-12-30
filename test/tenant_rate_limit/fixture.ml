module Db = Framework_db
module Pg = Db.Postgres
module Store = Framework_rate_limit.Tenant
module Notes = Shared_tenant_notes
module Members = Account_service.Shared_tenant
let ok = Result.get_ok
let quota = ok (Store.policy ~name:"tenant.notes.first" ~limit:1 ~window_seconds:12)
let capacity = 3

let () = Eio_main.run @@ fun env ->
  if Sys.getenv_opt "FRAMEWORK_ENV" <> Some "test" then invalid_arg "owned tenant fixture only";
  let stdenv = (env :> Caqti_eio.stdenv) and domain_mgr = Eio.Stdenv.domain_mgr env in
  let limited = Array.length Sys.argv > 2 && Sys.argv.(2) = "--limited" in
  let registry ~live ~notes ~store =
    let select () response = response in
    let routes = if limited then
        let previous = ref None in
        let assert_closed identity =
          let result = Pg.Shared_tenant.with_quota_key identity (fun _ -> Ok ()) in
          if result <> Error Db.Error.Closed then failwith "tenant quota identity escaped its read scope" in
        let charge policy identity =
          Option.iter assert_closed !previous;
          Eio.Fiber.both (fun () -> assert_closed identity) (fun () -> ());
          previous := Some identity;
          Store.admit store policy identity in
        let admission = ok (Members.read_admission ~policy:quota charge) in
        Notes.routes_with_read_admission admission
      else Notes.routes in
    ok (Framework_http.Http.create
      (ok (Account_browser.routes_with ~live ~select ~extend:(routes ~live:notes)))) in
  match Sys.argv.(1) with
  | "migrate" | "migrate-colocated" ->
      let module M = Framework_migrate.Migration in
      let shared = M.create ~version:"20261207070000" ~name:"shared_tenant_notes"
        ~up:(Db.Schema.Shared_tenant_v1.authority @ Notes.actions) ~down:None in
      let quota_migrations = if Sys.argv.(1) = "migrate" then [] else
        let up,down = ok (Store.schema ~capacity ~policies:[quota]) in
        [M.create ~version:"20261207070001" ~name:"tenant_rate_limit" ~up ~down:(Some down)] in
      let manifest = M.manifest (M.entries Demo_data.App_migrations.manifest @ (shared::quota_migrations)) in
      let config = ok (Pg.Config.migration ~uri:(Sys.getenv "FRAMEWORK_TEST_MIGRATION_URI") ()) in
      ignore (ok (Framework_migrate.Migrator.up ~stdenv config manifest))
  | "grants" ->
      List.iter (fun action -> print_endline (Db.Schema.sql action ^ ";"))
        (Db.Schema.Shared_tenant_v1.provision @ Notes.grants)
  | "routes" ->
      ignore (Cli_output.routes ~json:true (Ok (registry ~live:None ~notes:None ~store:None)))
  | "serve" ->
      let local user variable = ok (Pg.Config.local_runtime ~user ~uri:(Sys.getenv variable) ()) in
      let login = local "framework_account" "FRAMEWORK_ACCOUNTS_DATABASE_URL" in
      let data = local "framework_tenant_shared" "FRAMEWORK_TENANT_DATA_URL" in
      let issuer = local "framework_tenant_issuer" "FRAMEWORK_TENANT_ISSUER_URL" in
      let with_store run =
        if limited then Store.with_postgres ~stdenv ~uri:(Sys.getenv "FRAMEWORK_TENANT_LIMIT_DATABASE_URL")
          ~capacity (fun store -> run (Some store))
        else run None in
      ignore (ok (with_store (fun store ->
        Pg.with_pool ~stdenv data (fun data ->
          Pg.with_pool ~stdenv issuer (fun issuer ->
            let notes = ok (Notes.bind ~data ~issuer) in
            ok (Account_bootstrap.with_live ~stdenv ~domain_mgr ~config:login (fun live ->
              let routes = registry ~live:(Some live) ~notes:(Some notes) ~store in
              Eio.Switch.run @@ fun sw ->
              ignore (ok (Framework_http_bootstrap.run ~sw ~net:(Eio.Stdenv.net env)
                ~clock:(Eio.Stdenv.mono_clock env) ~port:0
                ~on_listening:(fun port -> Printf.printf "LISTENING 127.0.0.1:%d\n%!" port) routes));
              Ok ()));
            Ok ())))))
  | _ -> invalid_arg "unknown tenant fixture command"
