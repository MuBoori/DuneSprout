(* outbound-02 Task 8: measure_probe GUARD WORK FILE TOOL WAY RUNS AT_ONCE runs
   the test fixture TOOL RUNS times, AT_ONCE at once, and prints one JSON object
   with the time of every run. measure.py drives it and explains the figures.

   WAY is "guard", which is Framework_process.run after the production startup,
   or "bare", the control: the same program, started by the same Eio call that
   starts the guard, with the same three pipes, and nothing else around it. *)
module P = Framework_process

let bare_arguments tool = [Filename.basename tool; "clock"; "measure"]

(* A program may run 16 times at once, so more needs several declarations. *)
let per_program = 16
let declared index =
  match P.Program.declare ~name:(Printf.sprintf "tool-%d" index) ~args:P.Args.(literal "clock" @@ literal "measure" empty)
          ~effect_kind:P.Program.Read_only
          ~limits:{ max_stdin = 0; max_stdout = 64; max_stderr = 64; cpu_seconds = 10; file_bytes = 0; open_files = 64;
                    address_space = 1024 * 1024 * 1024 }
          ~timeouts:{ idle_ms = 60_000; total_ms = 60_000 } ~max_concurrent:per_program () with
  | Ok program -> program
  | Error _ -> failwith "declaration"

let guarded runner program =
  match P.run runner P.Scope.ambient (P.invoke program) with
  | Ok result when result.stderr = "" -> result.stdout
  | Ok _ -> failwith "standard error"
  | Error error -> failwith (P.Error.code error)

let bare env tool =
  Eio.Switch.run @@ fun sw ->
  let child_input, input = Eio_unix.pipe sw in
  let output, child_output = Eio_unix.pipe sw in
  let errors, child_errors = Eio_unix.pipe sw in
  let given number flow = number, Eio_unix.Resource.fd flow, `Blocking in
  let process = Eio_unix.Process.spawn_unix ~sw (Eio.Stdenv.process_mgr env)
      ~fds:[given 0 child_input; given 1 child_output; given 2 child_errors] ~env:[||] ~executable:tool
      (bare_arguments tool) in
  Eio.Flow.close child_input; Eio.Flow.close child_output; Eio.Flow.close child_errors;
  Eio.Flow.close input;
  let all flow = Eio.Buf_read.(parse_exn ~max_size:4096 take_all) flow in
  let output, errors = Eio.Fiber.pair (fun () -> all output) (fun () -> all errors) in
  match Eio.Process.await process with
  | `Exited 0 when errors = "" -> output
  | `Exited _ | `Signaled _ -> failwith "the program failed"

let () =
  let guard, work_directory, program_file, tool, way, runs, at_once = match Sys.argv with
    | [|_; guard; work; file; tool; way; runs; at_once|] ->
        guard, work, file, tool, way, int_of_string runs, int_of_string at_once
    | _ -> prerr_endline "arguments"; exit 2 in
  let programs = Array.init ((at_once + per_program - 1) / per_program) declared in
  let registry = match P.Registry.make ~max_concurrent:at_once
      (List.map (fun program -> P.Program.Program program) (Array.to_list programs)) with
    | Ok registry -> registry | Error _ -> failwith "registry" in
  let settings = match Framework_process_startup.settings ~guard ~work_directory ~program_file with
    | Ok settings -> Some settings | Error _ -> failwith "settings" in
  Eio_main.run @@ fun env ->
  let clock = Eio.Stdenv.mono_clock env in
  let measure start =
    let running = ref 0 and peak = ref 0 and samples = ref [] and left = ref runs in
    let once worker =
      incr running;
      peak := max !peak !running;
      let before = Unix.gettimeofday () and began = Eio.Time.Mono.now clock in
      let said = start worker in
      let whole = Mtime.Span.to_float_ns (Mtime.span began (Eio.Time.Mono.now clock)) /. 1e6 in
      decr running;
      (* When the program's main function began, by the same wall clock. *)
      float_of_string said -. before *. 1e3, whole in
    let workers each = Eio.Fiber.all (List.init at_once (fun worker () -> each worker)) in
    workers (fun worker -> ignore (once worker : float * float));
    peak := 0;
    let cpu = Unix.times () and began = Eio.Time.Mono.now clock in
    let rec work worker =
      if !left > 0 then (
        decr left;
        let sample = once worker in
        samples := sample :: !samples;
        work worker) in
    workers work;
    let wall = Mtime.Span.to_float_ns (Mtime.span began (Eio.Time.Mono.now clock)) /. 1e6 in
    let after = Unix.times () in
    let list part = `List (List.rev_map (fun sample -> `Float (part sample)) !samples) in
    print_endline (Yojson.Basic.to_string (`Assoc [
      "backend", `String (Eio.Stdenv.backend_id env); "peak", `Int !peak; "wall_ms", `Float wall;
      "started_ms", list fst; "run_ms", list snd;
      "children_cpu_ms", `Float (1e3 *. (after.tms_cutime +. after.tms_cstime -. cpu.tms_cutime -. cpu.tms_cstime));
      "application_cpu_ms", `Float (1e3 *. (after.tms_utime +. after.tms_stime -. cpu.tms_utime -. cpu.tms_stime))])) in
  match way with
  | "bare" -> measure (fun _ -> bare env tool)
  | "guard" ->
      Framework_process_bootstrap.with_runner env settings registry (fun runner _ ->
        measure (fun worker -> guarded runner programs.(worker / per_program)))
  | _ -> failwith "way"
