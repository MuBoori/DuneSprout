open Cmdliner
module H = Framework_http.Http
module Limit = Framework_rate_limit
module Command = Demo_cli.Cli_command
module Cli = Demo_cli.Migration_cli
module Output = Demo_cli.Cli_output
module Runner = Framework_migrate.Migrator
module Listener = Framework_http_bootstrap

let ( let* ) = Result.bind
let get = function Ok value -> value | Error _ -> failwith "Public rate limiter unavailable"
let capacity = 2
let policy name = get (Limit.policy ~name ~limit:3 ~window_seconds:5)
let first = policy "baseline"
let second = policy "independent"
let third = policy "overflow"

let registry store =
  let endpoint name path policy =
    let path = get (Framework_core.Safe_url.of_string path) in
    get (Limit.public_get ~store ~policy ~name ~path ~reason:"Public rate limit example") in
  let charged name path rule =
    H.route (endpoint name path rule) (fun () () -> H.text "handler ran") in
  let health_path = get (Framework_core.Safe_url.of_string "/health") in
  let health = H.public_get ~name:"health" ~path:health_path ~reason:"Public health check" |> get in
  H.create [
    charged "limited" "/limited" first;
    charged "independent" "/independent" second;
    charged "overflow" "/overflow" third;
    H.route health (fun () () -> H.text "healthy")
  ]

let development () = match Sys.getenv_opt "FRAMEWORK_ENV" with
  | Some ("development" | "test") -> Ok ()
  | _ -> Output.fail 2 "invalid_environment" "The limiter example requires development or test"

let migration =
  let up,down = get (Limit.schema ~capacity ~policies:[first; second; third]) in
  Framework_migrate.Migration.create ~version:"20261205040000" ~name:"create_public_rate_limits"
    ~up ~down:(Some down)

let manifest = Framework_migrate.Migration.manifest [migration]
let migrate json = Cli.run ~json "migrate" (fun env ->
  let* () = development () in
  let* config = Cli.config () in
  let* steps = Runner.execute ~stdenv:(env :> Caqti_eio.stdenv) config manifest (Apply_version migration)
    |> Result.map_error Cli.migration_error in
  Ok (`List (List.map Cli.step_json steps)))

let serve () =
  let result = Cli.evaluate (fun env ->
    let* () = development () in
    let* uri = Cli.required "FRAMEWORK_PUBLIC_LIMIT_DATABASE_URL" in
    let listener = get (Listener.validate ~clock:env#mono_clock ~port:0 ()) in
    get (Limit.with_postgres ~stdenv:(env :> Caqti_eio.stdenv) ~uri ~capacity (fun store ->
      let http = get (registry (Some store)) in
      Eio.Switch.run (fun sw ->
        get (Listener.run_validated ~sw ~net:env#net listener http
          ~on_listening:(fun port -> Printf.printf "LISTENING 127.0.0.1:%d\n%!" port)));
      Ok ()));
    Ok ()) in
  match result with Ok () -> 0 | Error error -> Output.emit ~json:false "serve" (Error error)

let inspect json context =
  let synchronous = get (Event_bootstrap.registry [] [] []) in
  let jobs = get (Queue_bootstrap.registry [] []) in
  let catalog = get (Event_plan.catalog ~synchronous ~jobs []) in
  Demo_cli.Discovery.inspect ~json context ~catalog ~migrations:manifest
    ~routes:(Result.map_error (fun _ -> ()) (registry None))

let () =
  let command ~name ~doc ~effect_kind ~json_output term =
    get (Command.make ~name ~doc ~effect_kind ~json_output ~variant:No_variant term) in
  let routes json = Demo_cli.Cli_output.routes ~json (Result.map_error (fun _ -> ()) (registry None)) in
  let application = get (Command.group ~name:"public-rate-limit" ~version:"0.1.0-dev" [
    command ~name:"routes" ~doc:"Show the compiled route declarations." ~effect_kind:Offline_read ~json_output:true
      (Command.lift Term.(const routes $ Cli.json));
    command ~name:"inspect" ~doc:"Inspect the application and its effects offline." ~effect_kind:Offline_read ~json_output:true
      Term.(const inspect $ Cli.json);
    command ~name:"migrate" ~doc:"Install the declared rate-limit tables and policies." ~effect_kind:Database_write ~json_output:true
      (Command.lift Term.(const migrate $ Cli.json));
    command ~name:"serve" ~doc:"Start the local rate-limited service." ~effect_kind:Listener ~json_output:false
      (Command.lift Term.(const serve $ const ()));
  ]) in
  exit (Cmd.eval' application)
