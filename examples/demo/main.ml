open Cmdliner
let ( let* ) = Result.bind
module Command = Demo_cli.Cli_command

module Listener = Framework_http_bootstrap

let invalid message = prerr_endline message; 2

let listener_error = function
  | Listener.Production_listener_disabled -> prerr_endline "Production listener disabled"; 3
  | Listener.Invalid_environment -> invalid "Invalid environment"
  | Listener.Invalid_limits -> invalid "Invalid limits"

let account_config () =
  let open Framework_db.Postgres in
  match Sys.getenv_opt "FRAMEWORK_ACCOUNTS_DATABASE_URL" with
  | None -> Error Account_bootstrap.Invalid_configuration
  | Some uri ->
      Config.runtime ~max_connections:4 ~max_waiting:8 ~checkout_timeout:1.
        ~lock_timeout_ms:1000 ~statement_timeout_ms:3000 ~uri ()
      |> Result.map_error (fun _ -> Account_bootstrap.Invalid_configuration)

let account_error = function
  | Account_bootstrap.Invalid_configuration -> invalid "Invalid account configuration"
  | Services_unavailable -> prerr_endline "Account services unavailable"; 5

let account_profiles ~parts ~recent mode =
  let open Account_bootstrap in
  let required name = Option.to_result ~none:Invalid_configuration (Sys.getenv_opt name) in
  let* primary = account_config () in
  match recent, mode with
  | false, (`V1 | `Mixed as mode) ->
      let* configs = partition_primary ~parts primary in
      Ok (List.map (fun config -> `Primary (mode, config)) configs)
  | false, `Promote ->
      let* uri = required "FRAMEWORK_ACCOUNTS_REHASH_DATABASE_URL" in
      let* config = rehash_config ~primary ~uri in
      let* configs = partition_rehash ~parts config in
      Ok (List.map (fun config -> `Promotion config) configs)
  | true, (`V1 | `Mixed as mode) ->
      let* uri = required "FRAMEWORK_ACCOUNTS_RECENT_DATABASE_URL" in
      let* config = recent_config ~primary ~uri in
      let* configs = partition_recent ~parts config in
      Ok (List.map (fun config -> `Recent (mode, config)) configs)
  | true, `Promote -> Error Invalid_configuration

let with_profile budgets ~stdenv ~domain_mgr profile run =
  let open Account_bootstrap in
  let choose local shared = match budgets with None -> local | Some budgets -> shared ~budgets in
  match profile with
  | `Primary (`V1, config) -> (choose with_live with_shared_live) ~stdenv ~domain_mgr ~config run
  | `Primary (`Mixed, config) ->
      (choose with_mixed_passwords with_shared_mixed_passwords) ~stdenv ~domain_mgr ~config run
  | `Promotion config -> (choose with_rehash with_shared_rehash) ~stdenv ~domain_mgr ~config run
  | `Recent (mode, config) ->
      (choose with_recent_password with_shared_recent_password) ~stdenv ~domain_mgr ~config
        ~mixed:(mode = `Mixed) ~purposes:Demo_cli.Demo_routes.recent_purposes run

let listening port = Printf.printf "LISTENING 127.0.0.1:%d\n%!" port

let serve_single env validated ~recent ~locale ~notice_uri profiles =
  let stdenv = (env :> Caqti_eio.stdenv) and domain_mgr = Eio.Stdenv.domain_mgr env in
  let run ?live ?notices () =
    match Demo_cli.Demo_routes.create ~recent ?live ?notices ?locale () with
    | Error () -> invalid "Invalid route registry"
    | Ok registry ->
        Eio.Switch.run @@ fun sw ->
        match Listener.run_validated ~sw ~net:(Eio.Stdenv.net env)
            ~trace_random:(Eio.Stdenv.secure_random env) ~on_listening:listening validated registry with
        | Ok () -> 0 | Error error -> listener_error error in
  match profiles with
  | None -> Ok (run ())
  | Some [profile] ->
      with_profile None ~stdenv ~domain_mgr profile (fun live ->
        match notice_uri with
        | None -> Ok (run ~live ())
        | Some uri ->
            let* jobs = Demo_application_jobs.registry
              |> Result.map_error (fun _ -> Account_bootstrap.Invalid_configuration) in
            Notice_browser.with_local ~stdenv ~domain_mgr ~uri jobs (fun notices -> Ok (run ~live ~notices ()))
            |> Result.map_error (function Notice_browser.Invalid_configuration -> Account_bootstrap.Invalid_configuration
                                        | Services_unavailable -> Services_unavailable))
  | Some _ -> Error Account_bootstrap.Invalid_configuration

let serve_workers env validated ~domains ~recent ~locale profiles =
  let* accounts = match profiles with
    | None -> Ok None
    | Some profiles ->
        let* budgets = Account_bootstrap.Budgets.create () in
        Ok (Some (budgets, profiles)) in
  Eio.Switch.run @@ fun sw ->
  let outcome = Listener.run_workers_validated ~sw ~env ~domains ~on_listening:listening validated
      ~with_worker:(fun worker serve ->
        let run ?live () = match Demo_cli.Demo_routes.create ~recent ?live ?locale () with
          | Ok registry -> serve registry
          | Error () -> raise (Listener.Worker_refused Listener.Worker_startup_failed) in
        match accounts with
        | None -> run ()
        | Some (budgets, profiles) ->
            let profile = List.nth profiles (Listener.Worker.index worker) in
            match with_profile (Some budgets) ~stdenv:(env :> Caqti_eio.stdenv)
                ~domain_mgr:(Eio.Stdenv.domain_mgr env) profile (fun live -> Ok (run ~live ())) with
            | Ok () -> ()
            | Error _ -> raise (Listener.Worker_refused Listener.Worker_startup_failed)) in
  match outcome with
  | Ok () -> Ok 0
  | Error _ -> prerr_endline "Listener unavailable"; Ok 5

let serve accounts account_passwords recent locale port request_timeout max_body_bytes max_header_bytes keep_alive http_domains =
  if Option.exists (fun raw -> not (Demo_cli.Demo_routes.valid_locale raw)) locale then invalid "Invalid locale" else
  try Eio_main.run @@ fun env ->
    let clock = Eio.Stdenv.mono_clock env in
    let max_connections = if accounts then Some 32 else None in
    let limits =
      let* validated = Listener.validate ~clock ~port ~request_timeout ~max_body_bytes ~max_header_bytes
          ?max_connections ~keep_alive () in
      let* domains = Listener.Domains.of_int http_domains in
      if accounts && (max_body_bytes = 0 || max_body_bytes > 65536 ||
                      max_header_bytes > 16384 || request_timeout > 15.) then Error Listener.Invalid_limits
      else Ok (validated, domains) in
    match limits with
    | Error error -> listener_error error
    | Ok (validated, domains) ->
        let parts = Listener.Domains.count domains in
        let notice_uri = if accounts then Sys.getenv_opt "FRAMEWORK_NOTICE_DATABASE_URL" else None in
        let profiles =
          if parts > 1 && Option.is_some notice_uri then Error Account_bootstrap.Invalid_configuration
          else if accounts then Result.map Option.some (account_profiles ~parts ~recent account_passwords)
          else if account_passwords = `V1 && not recent then Ok None
          else Error Account_bootstrap.Invalid_configuration in
        let result = Result.bind profiles (fun profiles ->
          if parts = 1 then serve_single env validated ~recent ~locale ~notice_uri profiles
          else serve_workers env validated ~domains ~recent ~locale profiles) in
        (match result with Ok code -> code | Error error -> account_error error)
  with Eio.Io _ | Unix.Unix_error _ -> prerr_endline "Listener unavailable"; 5

let recent_password = Arg.(value & flag & info ["recent-password"]
  ~doc:"Select the explicitly provisioned recent-password account routes.")

let serve_command =
  let accounts = Arg.(value & flag & info ["accounts"] ~doc:"Enable local account services.") in
  let account_passwords = Arg.(value & opt (enum ["v1", `V1; "mixed", `Mixed; "promote", `Promote]) `V1
    & info ["account-passwords"] ~doc:"Select v1, staged mixed-profile reads, or separately provisioned promotion.") in
  let locale = Arg.(value & opt (some string) None & info ["locale"] ~docv:"LANGUAGE"
    ~doc:"Select the home page language for this listener. The default is en.") in
  let port = Arg.(value & opt int 8080 & info ["port"] ~doc:"Loopback TCP port; 0 selects an available port.") in
  let timeout = Arg.(value & opt float 15. & info ["request-timeout"] ~doc:"Cooperative request deadline in seconds.") in
  let body = Arg.(value & opt int 65536 & info ["max-body-bytes"] ~doc:"Maximum decoded request-body bytes.") in
  let headers = Arg.(value & opt int 16384 & info ["max-header-bytes"] ~doc:"Maximum request line and headers in bytes.") in
  let keep_alive = Arg.(value & flag & info ["keep-alive"] ~doc:"Enable bounded HTTP/1.1 connection reuse on loopback.") in
  let domains = Arg.(value & opt int 1 & info ["http-domains"] ~docv:"COUNT"
    ~doc:"Serving domains (1–4, default 1). Account workers split four database connections and share crypto limits. Notices require one domain.") in
  Command.make_listener ~name:"serve" ~doc:"Run the development HTTP server on loopback."
    Term.(const (fun a b c d e f g h i j () -> serve a b c d e f g h i j) $ accounts $ account_passwords
      $ recent_password $ locale $ port $ timeout $ body $ headers $ keep_alive $ domains)

let routes_command =
  Command.make ~name:"routes" ~doc:"List the application's explicit access policies."
    ~effect_kind:Offline_read ~json_output:true ~variant:No_variant
    Term.(Command.lift
      (const (fun json recent -> Demo_cli.Cli_output.routes ~json (Demo_cli.Demo_routes.create ~recent ())) $
       Arg.(value & flag & info ["json"] ~doc:"Emit the versioned JSON route manifest.") $ recent_password))

let inspect_command catalog =
  let inspect json recent context =
    Demo_cli.Discovery.inspect ~package_inventory:Default_stack ~outbound:Demo_cli.Outbound_cli.registry ~process:Demo_cli.Process_cli.registry ~json context ~routes:(Demo_cli.Demo_routes.create ~recent ())
      ~catalog ~migrations:Demo_data.App_migrations.manifest in
  Command.make ~name:"inspect" ~doc:"Inspect compiled routes, migrations, commands, jobs and events offline."
    ~effect_kind:Offline_read ~json_output:true ~variant:No_variant
    Term.(const inspect $ Arg.(value & flag & info ["json"] ~doc:"Emit the versioned JSON application manifest.") $ recent_password)

let capabilities_command =
  Command.make ~name:"capabilities" ~doc:"List each command's production admission and grant class offline."
    ~effect_kind:Offline_read ~json_output:true ~variant:No_variant
    Term.(const (fun json context -> Demo_cli.Discovery.capabilities ~json context)
      $ Arg.(value & flag & info ["json"] ~doc:"Emit the versioned JSON capability manifest."))

let command_registry catalog =
  let jobs = Event_plan.jobs catalog in
  let manifest_version ~recent kind =
    let routes = Demo_cli.Demo_routes.create ~recent () in
    match kind with
    | Demo_cli.Schema_selection.Inspect ->
        Demo_cli.Discovery.inspect_version ~package_inventory:Default_stack ~outbound:Demo_cli.Outbound_cli.registry ~process:Demo_cli.Process_cli.registry ~catalog routes
    | Demo_cli.Schema_selection.Routes ->
        Option.map Demo_cli.Cli_output.routes_version (Result.to_option routes) in
  let rec collect descriptors = function
    | [] -> Command.group ~granted:Demo_cli.Audit_runtime.granted ~name:"framework-demo" ~version:"0.1.0-dev" (List.rev descriptors)
    | Ok descriptor :: rest -> collect (descriptor :: descriptors) rest
    | Error Command.Invalid_command_registry :: _ -> Error Command.Invalid_command_registry
  in
  collect [] ([serve_command; routes_command; inspect_command catalog; capabilities_command] @ Demo_cli.Developer_cli.commands ~migrations:Demo_data.App_migrations.manifest ~manifest_version ~recent_password
                         @ Demo_cli.Migration_cli.commands @ Demo_cli.Queue_cli.commands jobs @ Demo_cli.Event_cli.commands jobs
                         @ Demo_cli.Audit_cli.commands @ Demo_cli.Ops_cli.commands @ Demo_cli.Outbound_cli.commands
                         @ Demo_cli.Process_cli.commands)

let () =
  match Demo_application_jobs.registry with
  | Error _ -> prerr_endline "invalid_job_registry: Invalid job registry"; exit 2
  | Ok jobs ->
    let synchronous = Result.get_ok (Event_bootstrap.registry [] [] []) in
    match Event_plan.catalog ~synchronous ~jobs [Plan Demo_report_plan.plan; Plan Notice_plan.plan] with
    | Error _ -> prerr_endline "invalid_event_registry: Invalid event registry"; exit 2
    | Ok catalog -> match command_registry catalog with
  | Ok command -> exit (Demo_cli.Audit_runtime.eval command)
  | Error Command.Invalid_command_registry ->
      prerr_endline "invalid_command_registry: Invalid command registry";
      exit 2
