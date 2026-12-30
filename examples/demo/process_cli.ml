open Cmdliner
module P = Framework_process
module Startup = Framework_process_startup
module Bootstrap = Framework_process_bootstrap
module Grant = Framework_process_grant

type check = { program : string; invocation : P.invocation; expected : string }

(* The programs are OCaml code, whose runtime reserves some hundred MiB of
   addresses at its start. *)
let declare name args =
  match P.Program.declare ~name ~args ~effect_kind:P.Program.Read_only
          ~limits:{ max_stdin = 64; max_stdout = 256; max_stderr = 256; cpu_seconds = 2; file_bytes = 0; open_files = 16;
                    address_space = 1024 * 1024 * 1024 }
          ~timeouts:{ idle_ms = 5000; total_ms = 10_000 } ~max_concurrent:1 () with
  | Ok program -> program
  | Error _ -> invalid_arg "process program"

let count = declare "demo-count" P.Args.(literal "count" @@ option "--times" (int ~min:1 ~max:99) empty)
let echo = declare "demo-echo" P.Args.(literal "echo" empty)

let registry = match P.Registry.make P.Program.[Program count; Program echo] with
  | Ok registry -> registry
  | Error _ -> invalid_arg "process registry"

let greeting = "framework-demo process:check\n"
let checks = [
  { program = "demo-count"; invocation = P.invoke count 3; expected = "1\n2\n3\n" };
  { program = "demo-echo"; invocation = P.invoke ~stdin:greeting echo; expected = greeting } ]

let row_result check = function
  | Ok (result : P.result) when result.stdout = check.expected && result.stderr = "" -> "ok"
  | Ok _ -> "unexpected_output"
  | Error error -> P.Error.code error

(* Program names are public: discovery prints them. *)
let unknown check ~what ~earlier ~not_started =
  let programs label = function [] -> "" | names -> Printf.sprintf " %s: %s." label (String.concat ", " names) in
  Cli_output.fail 5 "outcome_unknown" (Printf.sprintf "Program %s ran %s before another run.%s%s" check.program what
    (programs "Earlier" (List.map (fun (name, result) -> Printf.sprintf "%s (%s)" name result) earlier))
    (programs "Not started" (List.map (fun check -> check.program) not_started)))

let report ~selected rows =
  Ok (`Assoc ["runs", `List (List.map (fun (name, result) ->
        `Assoc ["program", `String name; "result", `String result]) rows)],
      List.for_all (fun (name, result) -> result = "ok" || not (List.mem name selected)) rows)

let finish ~json report = Cli_output.emit_report ~json "process:check" ~failure:"runs_failed" report

let settle start run =
  Cli_output.settle ~expected:(function Startup.Cleanup_failed | Eio.Io _ | Unix.Unix_error _ -> true | _ -> false) start run

(* Reads the operator settings and runs [start] on a fresh Eio loop. *)
let with_settings start run =
  match Startup.settings_of_environment ~read:Sys.getenv_opt with
  | Error Startup.Invalid_settings ->
      Cli_output.fail 2 "invalid_configuration" "Invalid process runner configuration"
  | Ok settings -> settle (fun run -> Eio_main.run (fun env -> start env settings run)) run

(* [probe] also starts the check of every program that was not selected, under
   the run's own scope: it demonstrates the refusal and cannot widen anything. *)
let run_checks ~probe ~selected checks run =
  let rec from rows = function
    | [] -> report ~selected (List.rev rows)
    | check :: rest ->
        let unknown = unknown check ~earlier:(List.rev rows) ~not_started:rest in
        match run check.invocation with
        | Error P.Error.Cleanup_unconfirmed ->
            unknown
              ~what:"but its outcome is unknown and a process of it may still be running. Check the system"
        | Error P.Error.Outcome_unknown ->
            unknown
              ~what:"and may have had its effect, but its outcome is unknown. Check the effect"
        | result -> from ((check.program, row_result check result) :: rows) rest in
  from [] (List.filter (fun check -> probe || List.mem check.program selected) checks)

let check json probe (selected, scope) =
  finish ~json (with_settings
    (fun env settings run -> Bootstrap.with_runner env settings registry (fun runner _states -> run runner))
    (fun runner -> run_checks ~probe ~selected checks (P.run runner scope)))

let status json =
  Cli_output.emit ~json "process:status" (with_settings
    (fun env settings run -> Bootstrap.with_started env settings registry run)
    (fun started -> Ok (Startup.state_json started.states)))

(* The selection comes from the registry's own option, and in production the
   scope from the grant whose bound argv names it. *)
let programs registry =
  let select names = match Grant.select ~declared:registry names with
    | Error Grant.Program_not_declared -> None
    | Ok selected ->
        Some (function
          | None -> selected, Grant.development ~programs:selected
          | Some unsigned -> selected, Grant.production unsigned ~programs:selected) in
  Cli_command.{ programs = P.Registry.manifest registry; select }

let check_exits = Cli_command.exits [
  0, "when every selected program's result is ok.";
  1, "when at least one selected program's result is not ok (audit outcome runs_failed). With $(b,--json) the \
      envelope still holds every row.";
  2, "on invalid_process_selection, invalid_environment or invalid_configuration.";
  3, "on production_guard or an operator grant refusal.";
  4, "when the audit or grant store refuses, before any run.";
  5, "on outcome_unknown: a program ran and its outcome is unknown, or a process of it may still be running. The \
      message names it, the programs tried before it with their results, and the ones that were not started. Also on \
      operation_failed, for example when the private directory cannot be removed: the rows are then lost and programs \
      may have run." ]

let status_exits = Cli_command.exits [
  0, "when the state was reported, also when programs are disabled.";
  2, "on invalid_configuration.";
  5, "on operation_failed, for example when the private directory cannot be removed." ]

let commands =
  let json = Arg.(value & flag & info ["json"] ~doc:"Emit one versioned JSON envelope.") in
  let probe = Arg.(value & flag & info ["probe-unlisted"]
    ~doc:"Also try every declared program that was not selected, to show that each such run is refused.") in
  [
    Cli_command.make_external_process ~exits:check_exits ~name:"process:check"
      ~doc:"Run each selected program of the demo once, with fixed values, and report each result. In production it needs --force and a single-use external grant for this exact invocation."
      ~json ~programs:(programs registry)
      Term.(const check $ json $ probe);
    Cli_command.make ~exits:status_exits ~name:"process:status"
      ~doc:"Report which compiled programs can run, from the operator settings. It runs the process guard's startup checks and starts no program."
      ~effect_kind:Offline_read ~json_output:true ~variant:No_variant
      Term.(const (fun json _context -> status json) $ json);
  ]
