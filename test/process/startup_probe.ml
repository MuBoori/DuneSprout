(* outbound-02 Task 4: startup_probe GUARD DIGEST WORK PROGRAMS ENVIRONMENT MODE
   starts Framework_process_testing.with_started for three programs and prints
   the state list. GUARD "-" means no settings. "plain" ends there; "raise"
   raises from the callback. "ask" answers one command per line of standard
   input until its end:
     admit NAME    the reason, or what a run would get
     disable NAME  records an unconfirmed cleanup
     inherit NAME  whether a child process gets the admitted descriptor
   and after the callback says what is left. "wide" is "plain" for 64 programs,
   p00 to p63. "cancel" cancels the start 0.3 s after the file FW_CANCEL_AFTER
   exists and prints "cancelled" and how many more descriptors are open than
   before. With FW_CLOCK_BEHIND the wall clock that the startup sees is so many
   seconds slow. This program's output may hold paths: it stands for a runner,
   not for a status report. *)
module I = Framework_process_internal
module S = Framework_process_startup
module N = I.Installation

external descriptor : int -> Unix.file_descr = "%identity"

(* This program started again: exit status 3 when it has that file open. *)
let holds dev ino =
  let same fd = match Unix.fstat (descriptor fd) with
    | st -> st.st_dev = dev && st.st_ino = ino
    | exception Unix.Unix_error _ -> false in
  exit (if List.exists same (List.init 253 (fun i -> i + 3)) then 3 else 0)

let open_descriptors () =
  let is_open fd = match Unix.fstat (descriptor fd) with _ -> true | exception Unix.Unix_error _ -> false in
  List.length (List.filter is_open (List.init 256 Fun.id))

let inherited fd =
  let st = Unix.fstat fd in
  let arguments = [|Sys.executable_name; "--holds"; string_of_int st.st_dev; string_of_int st.st_ino|] in
  let child = Unix.create_process arguments.(0) arguments Unix.stdin Unix.stdout Unix.stderr in
  (* Eio's SIGCHLD handler interrupts the wait. *)
  let rec wait () = try Unix.waitpid [] child with Unix.Unix_error (Unix.EINTR, _, _) -> wait () in
  match wait () with
  | _, Unix.WEXITED 0 -> "closed" | _, Unix.WEXITED 3 -> "inherited" | _ -> "failed"

let program name =
  match I.Program.declare ~name ~args:I.Args.empty ~effect_kind:I.Program.Read_only
          ~limits:{ max_stdin = 0; max_stdout = 0; max_stderr = 0; cpu_seconds = 1; file_bytes = 0; open_files = 8;
                    address_space = 64 * 1024 * 1024 }
          ~timeouts:{ idle_ms = 1000; total_ms = 1000 } ~max_concurrent:1 () with
  | Ok program -> I.Program.Program program
  | Error _ -> exit 3

let say json = print_endline (Yojson.Basic.to_string json)

let content fd =
  ignore (Unix.lseek fd 0 Unix.SEEK_SET);
  Framework_custody.sha256_opened fd (Unix.fstat fd).st_size

let label = function I.Error.Program_disabled reason -> I.Error.disabled_label reason | error -> I.Error.code error

let admit installation name = match N.admit installation name with
  | Error reason -> `String (label reason)
  | Ok launch ->
      `Assoc ["guard", `String launch.guard; "directory", `String launch.working_directory; "path", `String launch.path;
              "base_name", `String launch.base_name; "content", `String (content launch.descriptor)]

let answer installation line = match String.split_on_char ' ' line with
  | ["admit"; name] -> say (admit installation name)
  | ["disable"; name] -> N.disable installation name I.Error.Cleanup_unconfirmed; say (`String "done")
  | ["inherit"; name] ->
      say (`String (match N.admit installation name with
        | Ok launch -> inherited launch.descriptor | Error reason -> label reason))
  | _ -> exit 5

(* The clock of [env], [behind] seconds slow. *)
let slow_clock env behind =
  let module Slow = struct
    type t = unit
    type time = float
    let now () = Eio.Time.now (Eio.Stdenv.clock env) -. behind
    let sleep_until () time = Eio.Time.sleep_until (Eio.Stdenv.clock env) (time +. behind)
  end in
  Eio_unix.Stdenv.override env ~clock:(Eio.Resource.T ((), Eio.Time.Pi.clock (module Slow)))

let rec until_exists clock file =
  if not (Sys.file_exists file) then (Eio.Time.sleep clock 0.01; until_exists clock file)

let () =
  (match Sys.argv with
   | [|_; "--holds"; dev; ino|] -> holds (int_of_string dev) (int_of_string ino)
   | _ -> ());
  let guard, digest, work_directory, program_file, environment, mode = match Sys.argv with
    | [|_; guard; digest; work; programs; environment; ("plain" | "ask" | "raise" | "wide" | "cancel" as mode)|] ->
        guard, digest, work, programs, environment, mode
    | _ -> exit 2 in
  let environment = match environment with
    | "development" -> Framework_core.Configuration.Development | "test" -> Test | "production" -> Production
    | _ -> exit 2 in
  let names = if mode = "wide" then List.init 64 (Printf.sprintf "p%02d") else ["c-tool"; "a-tool"; "b-tool"] in
  let registry = match I.Registry.make (List.map program names) with
    | Ok registry -> registry | Error _ -> exit 3 in
  let settings = if guard = "-" then None else match S.settings ~guard ~work_directory ~program_file with
    | Ok settings -> Some settings | Error S.Invalid_settings -> exit 4 in
  let kept = ref None in
  Eio_main.run @@ fun env ->
  let env = match Sys.getenv_opt "FW_CLOCK_BEHIND" with
    | Some seconds -> slow_clock env (float_of_string seconds) | None -> env in
  let before = open_descriptors () in
  let start run =
    if mode <> "cancel" then run ()
    else match Eio.Fiber.first (fun () -> run (); "started") (fun () ->
        until_exists (Eio.Stdenv.clock env) (Sys.getenv "FW_CANCEL_AFTER");
        Eio.Time.sleep (Eio.Stdenv.clock env) 0.3; "cancelled") with
      | said -> Printf.printf "%s %d\n%!" said (open_descriptors () - before) in
  (match start @@ fun () -> Framework_process_testing.with_started env ~environment ~guard_sha256:digest settings registry
           (fun (started : S.started) ->
     say (S.state_json started.states);
     let admitted name = Result.to_option (N.admit started.installation name) in
     if mode = "raise" then raise Exit;
     if mode = "ask" then (
       kept := Some (started.installation, List.filter_map admitted ["a-tool"; "b-tool"; "c-tool"]);
       In_channel.fold_lines (fun () line -> answer started.installation line) () stdin)) with
   | () -> ()
   | exception Exit -> print_endline "raised"
   | exception S.Cleanup_failed -> print_endline "cleanup_failed");
  Option.iter (fun (installation, launches) ->
    let closed (launch : N.launch) = match Unix.fstat launch.descriptor with
      | _ -> false | exception Unix.Unix_error (Unix.EBADF, _, _) -> true in
    say (`Assoc ["after", admit installation "a-tool"; "closed", `Bool (List.for_all closed launches)])) !kept
