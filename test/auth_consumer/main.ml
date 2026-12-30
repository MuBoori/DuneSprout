(* Reviewed test-only composition root. No access to Kit or its controller. *)
let or_fail stage = function Ok value -> value | Error _ -> failwith ("installed Auth " ^ stage ^ " failed")

let () =
  let mode = match Array.to_list Sys.argv |> List.tl with
    | ["serve"; "--accounts"; "--login-flash"; "--port=0"] -> `Flash
    | ["serve"; "--accounts"; "--port=0"] -> `Current
    | ["serve"; "--accounts"; "--account-passwords=mixed"; "--port=0"] -> `Mixed
    | ["serve"; "--accounts"; "--account-passwords=promote"; "--port=0"] -> `Promote
    | ["serve"; "--accounts"; "--recent-password"; "--port=0"] -> `Recent false
    | ["serve"; "--accounts"; "--recent-password"; "--port=0"; "--account-passwords=mixed"] -> `Recent true
    | _ -> failwith "expected owned fixture invocation" in
  let uri = match Sys.getenv_opt "FRAMEWORK_ACCOUNTS_DATABASE_URL" with
    | Some uri -> uri | None -> failwith "expected owned runtime database" in
  Eio_main.run @@ fun env ->
  let clock = Eio.Stdenv.mono_clock env in
  let listener =
    Framework_http_bootstrap.validate ~clock ~port:0 ~max_connections:32 () |> or_fail "listener configuration" in
  let config =
    (match mode with
    | `Flash -> Framework_db.Postgres.Config.local_runtime ~user:"framework_account" ~uri ()
    | _ -> Framework_db.Postgres.Config.runtime ~uri ~max_connections:4 ~max_waiting:8 ~checkout_timeout:1.
      ~lock_timeout_ms:1000 ~statement_timeout_ms:3000 ()) |> or_fail "database configuration" in
  let stdenv = (env :> Caqti_eio.stdenv) in
  let domain_mgr = Eio.Stdenv.domain_mgr env in
  let with_live run = match mode with
    | `Current | `Flash -> Account_bootstrap.with_live ~stdenv ~domain_mgr ~config run
    | `Mixed -> Account_bootstrap.with_mixed_passwords ~stdenv ~domain_mgr ~config run
    | `Promote ->
        let uri = Sys.getenv "FRAMEWORK_ACCOUNTS_REHASH_DATABASE_URL" in
        let config = Account_bootstrap.rehash_config ~primary:config ~uri |> or_fail "promotion configuration" in
        Account_bootstrap.with_rehash ~stdenv ~domain_mgr ~config run
    | `Recent mixed ->
        let uri = Sys.getenv "FRAMEWORK_ACCOUNTS_RECENT_DATABASE_URL" in
        let config = Account_bootstrap.recent_config ~primary:config ~uri |> or_fail "recent configuration" in
        Account_bootstrap.with_recent_password ~stdenv ~domain_mgr ~config ~mixed
          ~purposes:Account_browser.recent_purposes run in
  let serve ?data live =
    let select () ticket = ticket in
    let routes = match mode with
      | `Flash ->
          Account_browser.routes_with_login_flash ~notice:Signed_in ~live:(Some live) ~select
            ~extend:(fun ~with_frame:_ ~current:_ -> Ok [])
      | `Recent _ ->
          let extend ~with_frame ~current = match data with
            | None -> Ok []
            | Some pool -> Recent_probe.routes ~pool ~select ~with_frame ~current in
          Account_browser.routes_with_recent ~live:(Some live) ~select ~extend
      | _ -> Account_browser.routes ~live:(Some live) ~select in
    let routes = or_fail "route declarations" routes in
    let app = Framework_http.Http.create routes |> or_fail "route assembly" in
    Eio.Switch.run (fun sw ->
      let on_listening port = Printf.printf "LISTENING 127.0.0.1:%d\n%!" port in
      Framework_http_bootstrap.run_validated ~sw ~net:(Eio.Stdenv.net env)
        ~on_listening listener app |> or_fail "listener start") in
  with_live (fun live ->
    match mode, Sys.getenv_opt "FRAMEWORK_TEST_RECENT_DATA_DATABASE_URL" with
    | `Recent _, Some uri ->
        let config = Framework_db.Postgres.Config.local_runtime_like ~primary:config
          ~user:"framework_recent_data" ~uri () |> or_fail "recent data configuration" in
        Framework_db.Postgres.with_pool ~stdenv config (fun pool -> serve ~data:pool live; Ok ())
        |> or_fail "recent data pool";
        Ok ()
    | _ -> serve live; Ok ())
  |> or_fail "service bootstrap"
