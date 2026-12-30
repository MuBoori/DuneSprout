open Cmdliner
module Pg = Framework_db.Postgres
module Listener = Framework_http_bootstrap
module Migration = Framework_migrate.Migration
module Runner = Framework_migrate.Migrator
module Cli = Demo_cli.Migration_cli
module Output = Demo_cli.Cli_output
module Command = Demo_cli.Cli_command

let ( let* ) = Result.bind
let get = function Ok value -> value | Error _ -> failwith "Account flash application unavailable"

let development () = match Sys.getenv_opt "FRAMEWORK_ENV" with
  | Some ("development" | "test") -> Ok ()
  | _ -> Output.fail 2 "invalid_environment" "The account flash example requires development or test"

let migration = M20261205030000_create_session_flash.migration
let manifest = Migration.manifest (Migration.entries Demo_data.App_migrations.manifest @ [migration])

let migrate action json =
  let operation = match action with
    | `Rollback -> "migrate:rollback"
    | `Preview | `Apply -> "migrate" in
  Cli.run ~json operation (fun env ->
    let* () = development () in
    let* config = Cli.config () in
    let stdenv = (env :> Caqti_eio.stdenv) in
    let apply = Runner.Apply_version migration in
    let result = match action with
      | `Preview -> Runner.pretend ~stdenv config manifest apply
      | `Rollback -> Runner.execute ~stdenv config manifest (Runner.Rollback_version migration)
      | `Apply -> Runner.execute ~stdenv config manifest apply in
    Result.map (fun steps -> `List (List.map Cli.step_json steps))
      (Result.map_error Cli.migration_error result))

let status json =
  Cli.run ~json "migrate:status" (fun env ->
    let* () = development () in
    let* config = Cli.config () in
    let* rows = Result.map_error Cli.migration_error
      (Runner.status ~stdenv:(env :> Caqti_eio.stdenv) config manifest) in
    Ok (`List (List.map Demo_cli.Migration_status.json rows)))

let application live =
  let* routes = Account_browser.routes_with_login_flash ~notice:Signed_in ~live
    ~select:(fun () reply -> reply) ~extend:(fun ~with_frame:_ ~current:_ -> Ok []) in
  Framework_http.Http.create routes

let inspect json context =
  let jobs = get (Queue_bootstrap.registry [] []) in
  let synchronous = get (Event_bootstrap.registry [] [] []) in
  let catalog = get (Event_plan.catalog ~synchronous ~jobs []) in
  Demo_cli.Discovery.inspect ~json context ~catalog ~migrations:manifest
    ~routes:(Result.map_error (fun _ -> ()) (application None))

let serve () =
  let result = Cli.evaluate (fun env ->
    let* () = development () in
    let* uri = Cli.required "FRAMEWORK_ACCOUNTS_DATABASE_URL" in
    let config = get (Pg.Config.local_runtime ~user:"framework_account" ~uri ()) in
    let listener = get (Listener.validate ~clock:env#mono_clock ~port:0 ()) in
    let stdenv = (env :> Caqti_eio.stdenv) in
    get (Account_bootstrap.with_live ~stdenv ~domain_mgr:env#domain_mgr ~config (fun live ->
      let http = get (application (Some live)) in
      Eio.Switch.run (fun sw ->
        get (Listener.run_validated ~sw ~net:env#net listener http
          ~on_listening:(fun port -> Printf.printf "LISTENING 127.0.0.1:%d\n%!" port)));
      Ok ()));
    Ok ()) in
  match result with Ok () -> 0 | Error error -> Output.emit ~json:false "serve" (Error error)

let command name doc effect_kind ~json_output term =
  get (Command.make ~name ~doc ~effect_kind ~json_output ~variant:No_variant term)

let migration_command name doc effect_kind action =
  command name doc effect_kind ~json_output:true (Command.lift Term.(const (migrate action) $ Cli.json))

let () =
  let commands = [
    command "inspect" "Inspect compiled routes, migrations and command effects offline." Offline_read
      ~json_output:true Term.(const inspect $ Cli.json);
    migration_command "preview" "Preview the pinned flash migration." Database_read `Preview;
    migration_command "migrate" "Apply the pinned flash migration." Database_write `Apply;
    migration_command "rollback" "Roll back the pinned flash migration." Database_write `Rollback;
    command "status" "Show migration status, including the optional flash." Database_read
      ~json_output:true (Command.lift Term.(const status $ Cli.json));
    command "serve" "Start the local flash-enabled account service." Listener
      ~json_output:false (Command.lift Term.(const serve $ const ()));
  ] in
  exit (Cmd.eval' (get (Command.group ~name:"account-flash" ~doc:"Opt-in account flash example" ~version:"0.1.0-dev" commands)))
