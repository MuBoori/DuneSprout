(* Test-only executable: the demo's own database command registrations
   (migration, notes, catalog, online index, queue, event, ops and audit)
   behind a hook gate instead of the audit gate. The hook prints
   [gate_hook <name>] on stderr. With FIXTURE_GATE=pass it then runs the
   command; otherwise it refuses with exit 97 and never runs it. A command
   whose database effect runs while Cmdliner evaluates its term opens a
   session before (or without) the hook. *)
module Command = Demo_cli.Cli_command

let gate : Command.gate = fun _context ~name ~json:_ _admission run ->
  prerr_endline ("gate_hook " ^ name);
  if Sys.getenv_opt "FIXTURE_GATE" = Some "pass" then run () else 97

(* FIXTURE_GATE=granted: the demo's granted gate, whose grant signature
   check first creates FIXTURE_MARK and waits (at most 30 s) for
   FIXTURE_RELEASE, so the test can count database sessions while the
   verification is paused. *)
let before_verify () =
  match Sys.getenv_opt "FIXTURE_MARK", Sys.getenv_opt "FIXTURE_RELEASE" with
  | Some mark, Some release ->
      close_out (open_out mark);
      let deadline = Unix.gettimeofday () +. 30. in
      while not (Sys.file_exists release) && Unix.gettimeofday () < deadline do Unix.sleepf 0.02 done
  | _ -> ()

(* A listener whose body would run in any environment: it prints a marker.
   Its production and invalid-environment refusals can only come from the
   registry ([Command.make_listener]). *)
let listener =
  Command.make_listener ~name:"fixture:listen" ~doc:"Test-only listener stub."
    (Cmdliner.Term.const (fun () -> prerr_endline "fixture_listener_body"; 0))

(* An external command (outbound-01 Task 9) whose scope is what the registry
   gave it: the selected names and the verified grant's expiry. Its body
   prints them, or raises with FIXTURE_FAIL=raise. *)
let external_ =
  let endpoints = ["in-a", "internal"; "out-a", "external"] in
  let select ~external_ ~internal =
    let named cls name = List.assoc_opt name endpoints = Some cls in
    if List.for_all (named "external") external_ && List.for_all (named "internal") internal
    then Some (fun unsigned -> List.sort compare (external_ @ internal), unsigned) else None in
  Command.make_external ~name:"fixture:external" ~doc:"Test-only external stub."
    ~json:Cmdliner.Arg.(value & flag & info ["json"]) ~endpoints:Command.{ endpoints; select }
    (Cmdliner.Term.const (fun (selected, (unsigned : Framework_grant.unsigned option)) ->
      if Sys.getenv_opt "FIXTURE_FAIL" = Some "raise" then failwith "fixture";
      Printf.printf "selected=%s expires_ms=%s\n" (String.concat "," selected)
        (Option.fold ~none:"-" ~some:(fun (u : Framework_grant.unsigned) -> Int64.to_string u.expires_ms) unsigned);
      0))

(* process:check with programs of its own (outbound-02 Task 6), through the test
   seam: the guard is the one that the settings name, whatever its digest, and
   the startup is that of development, because macOS enables no program in
   production. The runs themselves are admitted as in production when
   FRAMEWORK_ENV says so. The argument, the environment, the input and so the
   output of each run hold FIXTURE_SENTINEL. *)
let process =
  let module P = Framework_process in
  let module Cli = Demo_cli.Process_cli in
  let module Config = Framework_core.Configuration in
  let sentinel = Option.value (Sys.getenv_opt "FIXTURE_SENTINEL") ~default:"sentinel" in
  let declare name effect_kind args =
    match P.Program.declare ~name ~args ~environment:["FIXTURE_VALUE", sentinel] ~effect_kind
            ~limits:{ max_stdin = 256; max_stdout = 256; max_stderr = 256; cpu_seconds = 5; file_bytes = 0;
                      open_files = 16; address_space = 64 * 1024 * 1024 }
            ~timeouts:{ idle_ms = 5000; total_ms = 10_000 } ~max_concurrent:1 () with
    | Ok program -> program
    | Error _ -> failwith "fixture program" in
  let tag rest = P.Args.(positional (text Word ~max_bytes:128) rest) in
  let cat name = declare name P.Program.Read_only P.Args.(literal "cat" @@ tag empty) in
  let exits name effect_kind = declare name effect_kind P.Args.(literal "exit" @@ tag @@ literal "3" empty) in
  let work = exits "fixture-effect" P.Program.Effectful and other = cat "fixture-other"
  and read = cat "fixture-read" and refused = exits "fixture-status" P.Program.Read_only in
  let registry = match P.Registry.make P.Program.[Program work; Program other; Program read; Program refused] with
    | Ok registry -> registry
    | Error _ -> failwith "fixture registry" in
  let check program expected invocation = Cli.{ program; expected; invocation } in
  let checks = [
    check "fixture-effect" "" (P.invoke work sentinel);
    check "fixture-other" "another output" (P.invoke ~stdin:sentinel other sentinel);
    check "fixture-read" sentinel (P.invoke ~stdin:sentinel read sentinel);
    check "fixture-status" "" (P.invoke refused sentinel) ] in
  let guard_sha256 () =
    Framework_custody.sha256 (In_channel.with_open_bin (Sys.getenv "FRAMEWORK_PROCESS_GUARD") In_channel.input_all) in
  let run json probe (selected, scope) =
    let settings = Result.get_ok (Framework_process_startup.settings_of_environment ~read:Sys.getenv_opt) in
    let runs_as = Result.value (Config.environment ~read:Sys.getenv_opt ()) ~default:Config.Production in
    Cli.finish ~json (Cli.settle (fun run -> Eio_main.run (fun env ->
        Framework_process_testing.with_runner env ~environment:Config.Development ~runs_as
          ~guard_sha256:(guard_sha256 ()) settings registry (fun runner _states -> run runner)))
      (fun runner -> Cli.run_checks ~probe ~selected checks (P.run runner scope))) in
  let flag name = Cmdliner.Arg.(value & flag & info [name]) in
  let json = flag "json" in
  Command.make_external_process ~name:"fixture:process" ~doc:"Test-only program runs." ~json
    ~programs:(Cli.programs registry) Cmdliner.Term.(const run $ json $ flag "probe-unlisted")

let () =
  match Demo_application_jobs.registry with
  | Error _ -> prerr_endline "invalid_job_registry"; exit 2
  | Ok jobs ->
      let synchronous = Result.get_ok (Event_bootstrap.registry [] [] []) in
      match Event_plan.catalog ~synchronous ~jobs [Plan Demo_report_plan.plan; Plan Notice_plan.plan] with
      | Error _ -> prerr_endline "invalid_event_registry"; exit 2
      | Ok catalog ->
          let jobs = Event_plan.jobs catalog in
          let rec collect descriptors = function
            | [] when Sys.getenv_opt "FIXTURE_GATE" = Some "granted" ->
                Command.group ~granted:(Demo_cli.Audit_runtime.granted_gate ~before_verify ())
                  ~name:"framework-demo" ~version:"0.1.0-dev" (List.rev descriptors)
            | [] -> Command.group ~gate ~name:"framework-demo" ~version:"0.1.0-dev" (List.rev descriptors)
            | Ok descriptor :: rest -> collect (descriptor :: descriptors) rest
            | Error Command.Invalid_command_registry :: _ -> Error Command.Invalid_command_registry in
          match collect [] (Demo_cli.Migration_cli.commands @ Demo_cli.Queue_cli.commands jobs
                            @ Demo_cli.Event_cli.commands jobs @ Demo_cli.Audit_cli.commands
                            @ Demo_cli.Ops_cli.commands @ [listener]
                            @ if Sys.getenv_opt "FIXTURE_GATE" = Some "granted" then [external_; process] else []) with
          | Ok command -> exit (Demo_cli.Audit_runtime.eval command)
          | Error Command.Invalid_command_registry -> prerr_endline "invalid_command_registry"; exit 2
