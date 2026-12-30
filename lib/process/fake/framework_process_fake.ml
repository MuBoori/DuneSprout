module I = Framework_process_internal
module Clock = Framework_scripted.Clock
module Process = Framework_scripted.Process
module Program = I.Program
module Runner = I.Runner
module Installation = I.Installation
module Recorded = I.Program.Recorded

type runner = Runner.t

(* {2 Steps} *)

type fault =
  | Guard_breaks_before_start | Guard_breaks_after_start
  | Start_fails | Killed_by of int
  | Silent_after of string
  | Drips
  | Leaves_children

type action = Finish of { status : int; stdout : string; stderr : string } | Fault of fault
type step = { program : Program.declaration; action : action }

let finish ?(stdout = "") ?(stderr = "") ~status program =
  { program = Program.declaration program; action = Finish { status; stdout; stderr } }
let fail fault program = { program = Program.declaration program; action = Fault fault }

(* {2 Records} *)

(* An object, so that a structural dump shows nothing of the invocation. *)
type run = < name : string; invocation : Recorded.t >

let name run = run#name
let arguments run = Recorded.arguments run#invocation
let input run = Recorded.input run#invocation

let pp_run out run =
  let arguments = arguments run in
  Format.fprintf out "%s, %d arguments of %d bytes, input %d bytes" (name run) (List.length arguments)
    (List.fold_left (fun sum argument -> sum + String.length argument) 0 arguments) (String.length (input run))

(* {2 The guard of one run} *)

let containment, clean_word =
  if String.starts_with ~prefix:"linux" Played_system.name then Installation.Tree, "tree_clean"
  else Installation.Group, "group_clean"

let broken = `Signaled Sys.sigkill

(* What a record says of the program: its end, whether others of its tree were
   alive, and what ended it. *)
let killed ending = "signaled 9", "alone", ending
let exited status = Printf.sprintf "exited %d" status

(* The protocol of lib/process_guard/native/guard.c: the ready byte out, one frame
   in, and one record out. From the frame on, any byte on 3 is a stop, which is
   answered at any time. The arguments in the frame and the input are read and
   dropped: the records come from the engine's description. *)
let guard clock { program; action } process =
  let print text = Process.write process 1 text in
  let read_input () = Process.drain process 0 in
  let ready () =
    Process.write process 4 "R";
    let head = Process.read_exactly process 3 12 in
    let length = Int32.to_int (String.get_int32_be head 8) in
    ignore (Process.read_exactly process 3 (length - 12) : string) in
  let record (what, others, ending) =
    Process.write process 4 (Printf.sprintf "v1 %s %s %s %s\n" what others ending clean_word);
    `Exited 0 in
  (* The record is written after the race: a stop that comes while the program ends
     would otherwise write a second one. *)
  let runs work =
    ready ();
    record (Eio.Fiber.first
      (fun () -> ignore (Process.read_exactly process 3 (String.length I.Frame.stop) : string); killed "stopped")
      work) in
  match action with
  | Fault Guard_breaks_before_start -> broken
  | Fault Guard_breaks_after_start -> ready (); broken
  | Fault Start_fails -> ready (); record ("exec_failed", "alone", "ended")
  | Finish { status; stdout; stderr } -> runs (fun () ->
      read_input (); print stdout; Process.write process 2 stderr; exited status, "alone", "ended")
  | Fault (Killed_by signal) -> runs (fun () -> read_input (); Printf.sprintf "signaled %d" signal, "alone", "ended")
  | Fault Leaves_children -> runs (fun () -> read_input (); exited (List.hd program.accepted_exits), "children", "ended")
  | Fault (Silent_after text) -> runs (fun () ->
      print text; read_input (); Clock.silence clock ~within:Runner.Total_limit Runner.Idle_limit)
  | Fault Drips -> runs (fun () ->
      read_input (); print (String.make (min 16 program.limits.max_stdout) '.'); killed "deadline")

(* {2 The files}

   [Installation.admit] looks at real ones before each run. *)

type made = { path : string; as_made : Unix.stats }

(* The mode is set again because of the umask, and on Linux a directory in a setgid
   one becomes setgid too. *)
let make_directory path mode =
  Unix.mkdir path mode;
  Unix.chmod path mode;
  { path; as_made = Unix.lstat path }

let make_file path mode =
  let descriptor = Unix.openfile path [Unix.O_RDONLY; Unix.O_CREAT; Unix.O_EXCL; Unix.O_CLOEXEC] mode in
  match Unix.fchmod descriptor mode; Unix.fstat descriptor with
  | as_made -> descriptor, { path; as_made }
  | exception raised -> Unix.close descriptor; raise raised

let changed () = failwith "Framework_process_fake: a file of the double was changed, and is left where it is"

(* Whether that is still what was made. The system may give the number of what was
   removed again, so everything is asked but the time of the last reading, which
   another program may change. *)
let still { path; as_made } = { (Unix.lstat path) with st_atime = as_made.st_atime } = as_made

(* The directory around them changes with what is made and removed in it, so only what
   stays is asked. *)
let same_place { path; as_made } =
  let now = Unix.lstat path in
  now.st_dev = as_made.st_dev && now.st_ino = as_made.st_ino && now.st_kind = as_made.st_kind
  && now.st_uid = as_made.st_uid && now.st_perm = as_made.st_perm

(* Neither [lstat] nor [unlink] nor [rmdir] follows a link in the last part of a
   path, and [rmdir] takes only an empty directory. *)
let remove made =
  if not (still made) then changed ()
  else if made.as_made.st_kind = Unix.S_DIR then Unix.rmdir made.path else Unix.unlink made.path

(* Gives what [use] returned. [fault] is told of each file that could not be
   removed. The directory comes first: if it is another one, or a link, nothing in it
   is the double's. *)
let with_files ~fault names use =
  let root = Filename.temp_dir "framework-process-fake-" "" in
  Unix.chmod root 0o700;
  let inside = ref [] in
  let directory = { path = root; as_made = Unix.lstat root } in
  let keep made = inside := made :: !inside in
  let attempt work = try work () with raised -> fault raised (Printexc.get_raw_backtrace ()) in
  (* An empty directory that a test put there could have the same number and mode. So
     the double's own is known by what was in it: at least one thing was still as it
     was made. Before anything was made in it, no test has run. *)
  let release () = attempt (fun () ->
    if not (same_place directory) then changed ();
    let own = ref (!inside = []) in
    List.iter (fun made -> attempt (fun () -> remove made; own := true)) !inside;
    if !own then Unix.rmdir directory.path) in
  Fun.protect ~finally:release @@ fun () ->
  (* No program can have a name with a dot. *)
  let guard = Filename.concat root ".guard" and work = Filename.concat root ".work" in
  let descriptor, made = make_file guard 0o500 in
  Unix.close descriptor; keep made;
  keep (make_directory work 0o500);
  let programs = ref [] in
  let discard () = List.iter (fun (_, program) -> Installation.discard program) !programs in
  match
    List.iter (fun name ->
      let path = Filename.concat root name in
      let descriptor, made = make_file path 0o400 in
      keep made;
      programs := (name, Installation.program ~path ~descriptor made.as_made) :: !programs) names;
    Installation.guard guard, Installation.directory work
  with
  | Some guard, Some work -> use guard work !programs
  | _ -> discard (); failwith "Framework_process_fake: the engine refuses the files of the double"
  | exception raised -> discard (); raise raised

(* {2 The script} *)

let action_ok = function
  | Finish { status; _ } -> status >= 0 && status <= 255
  | Fault (Killed_by signal) -> signal >= 1 && signal <= 127
  | Fault _ -> true

let max_steps = 256

let script_ok registry ~disabled steps =
  let registered = I.Registry.registered registry in
  List.compare_length_with steps max_steps <= 0
  && List.for_all (fun step -> registered step.program && action_ok step.action) steps
  && List.for_all (fun ((program : Program.declaration), reason) ->
       registered program && List.for_all (fun (other, another) -> other != program || another = reason) disabled) disabled

(* {2 The scope} *)

type error = Not_test_environment | Invalid_script | Unexpected_call of string | Steps_left of string list

type state = {
  lock : Mutex.t;
  mutable steps : step list;
  mutable runs : run list;                (* the last first *)
  mutable unexpected : string option;     (* the first *)
  mutable broken : (exn * Printexc.raw_backtrace) option;   (* the first exception inside the double *)
}

(* A run takes the first step of its program. *)
let starting state (program : Program.declaration) invocation =
  Mutex.protect state.lock @@ fun () ->
  let name = program.name in
  state.runs <- object method name = name method invocation = invocation end :: state.runs;
  let rec take before = function
    | [] -> if state.unexpected = None then state.unexpected <- Some name; None
    | step :: rest when step.program == program -> state.steps <- List.rev_append before rest; Some step
    | step :: rest -> take (step :: before) rest in
  take [] state.steps

(* The engine takes an exception of a step or of the start of a guard for a guard
   that broke. *)
let note state raised trace =
  Mutex.protect state.lock (fun () -> if state.broken = None then state.broken <- Some (raised, trace))

(* The engine looks at its files once more when the guard is ready. When it cannot,
   the step has been taken and nothing else tells of it. Another refusal there is an
   ordinary one, for example because a run beside this one disabled the program. *)
let refused state = function
  | I.Error.Guard_broken ->
      note state (Failure "Framework_process_fake: the engine could not look at its files before the start of a program")
        (Printexc.get_callstack 10)
  | _ -> ()

(* What one run has of its own: a clock, and its step, which the engine tells just
   before it starts the guard. *)
let world state env () =
  let clock = Clock.create () and next = ref None in
  let played process = match !next with Some step -> guard clock step process | None -> broken in
  Runner.{
    env = Eio_unix.Stdenv.override env ~process_mgr:(Process.manager ~raised:(note state) played) ~mono_clock:(Clock.mono clock);
    limiting = (fun limit _ -> Clock.mono ~limit clock);
    starting = (fun program invocation -> next := starting state program invocation);
    refused = refused state }

(* Asked when the runner is closed, so nothing changes any more. *)
let outcome state result =
  let steps, runs, unexpected, broken = Mutex.protect state.lock (fun () ->
    state.steps, List.rev state.runs, state.unexpected, state.broken) in
  match broken, unexpected, steps with
  | Some (raised, trace), _, _ -> Printexc.raise_with_backtrace raised trace
  | None, Some name, _ -> Error (Unexpected_call name)
  | None, None, _ :: _ -> Error (Steps_left (List.map (fun step -> step.program.Program.name) steps))
  | None, None, [] -> Ok (result, runs)

let with_runner env ?(disabled = []) ?on_end registry steps run =
  let declaration (Program.Program program) = Program.declaration program in
  let disabled = List.map (fun (program, reason) -> declaration program, reason) disabled in
  match Framework_core.Configuration.environment ~read:Sys.getenv_opt () with
  | Error _ | Ok (Framework_core.Configuration.Development | Framework_core.Configuration.Production) ->
      Error Not_test_environment
  | Ok Framework_core.Configuration.Test when not (script_ok registry ~disabled steps) -> Error Invalid_script
  | Ok (Framework_core.Configuration.Test as environment) ->
      let state = { lock = Mutex.create (); steps; runs = []; unexpected = None; broken = None } in
      let refused, enabled = List.partition_map (fun program ->
        let program = declaration program in
        match List.assq_opt program disabled with
        | Some reason -> Left (program.name, Error reason) | None -> Right program.name) (I.Registry.programs registry) in
      let result = with_files ~fault:(note state) enabled @@ fun guard directory programs ->
        let installation = Installation.make ~guard directory containment
            (refused @ List.map (fun (name, program) -> name, Ok program) programs) in
        Fun.protect ~finally:(fun () -> Installation.close installation) @@ fun () ->
        Runner.with_runner env ~environment ~registry ~installation ?on_end ~world:(world state env)
          ~process_slots:(Atomic.make 0) run in
      outcome state result
