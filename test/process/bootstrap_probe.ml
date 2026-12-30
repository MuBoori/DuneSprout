(* outbound-02 Task 4: the production entry point, with its own guard digest and
   FRAMEWORK_ENV. Prints the state list for one program, and the environment. *)
module I = Framework_process_internal

let () =
  let guard, work_directory, program_file = match Sys.argv with
    | [|_; guard; work; programs|] -> guard, work, programs | _ -> exit 2 in
  let program = match I.Program.declare ~name:"a-tool" ~args:I.Args.empty ~effect_kind:I.Program.Read_only
      ~limits:{ max_stdin = 0; max_stdout = 0; max_stderr = 0; cpu_seconds = 1; file_bytes = 0; open_files = 8;
                address_space = 64 * 1024 * 1024 }
      ~timeouts:{ idle_ms = 1000; total_ms = 1000 } ~max_concurrent:1 () with
    | Ok program -> I.Program.Program program | Error _ -> exit 3 in
  let registry = match I.Registry.make [program] with Ok registry -> registry | Error _ -> exit 3 in
  let settings = match Framework_process_startup.settings ~guard ~work_directory ~program_file with
    | Ok settings -> Some settings | Error _ -> exit 4 in
  Eio_main.run @@ fun env ->
  let show states = print_endline (Yojson.Basic.to_string (Framework_process_startup.state_json states)) in
  Framework_process_bootstrap.with_started env settings registry (fun started -> show started.states);
  Framework_process_bootstrap.with_runner env settings registry @@ fun runner states ->
  show states;
  print_endline (match I.Runner.environment runner with
    | Development -> "development" | Test -> "test" | Production -> "production");
  print_endline (match I.Installation.admit (I.Runner.installation runner) "a-tool" with
    | Ok _ -> "ready"
    | Error (I.Error.Program_disabled reason) -> I.Error.disabled_label reason
    | Error error -> I.Error.code error)
