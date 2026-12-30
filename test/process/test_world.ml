(* outbound-03 Task 1: what one run uses from outside the engine, and the
   counter for the cap of the process. The real engine starts a stand-in guard
   here: a script that speaks the guard's protocol in one of a few ways and
   starts no program. *)
module I = Framework_process_internal
module P = I.Program
module R = I.Runner

(* {2 An environment that notes its use} *)

module Noted = struct
  type t = { real : Eio_unix.Process.mgr_ty Eio.Std.r; note : unit -> unit }
  let spawn_unix t ~sw ?cwd ?pgid ?uid ?gid ?login_tty ~env ~fds ~executable args =
    t.note ();
    Eio_unix.Process.spawn_unix ~sw t.real ?cwd ?pgid ?uid ?gid ?login_tty ~fds ~env ~executable args
end
module Noting_manager = Eio_unix.Process.Make_mgr (Noted)

(* [start] before each start, [clock] at each use of the monotonic clock, [sleep] with the whole seconds of each
   wait on it, [wall] at each look at the other. *)
let noting ?(start = ignore) ?(clock = ignore) ?(sleep = ignore) ?(wall = ignore) env =
  let real = Eio.Stdenv.mono_clock env and real_wall = Eio.Stdenv.clock env in
  let module Mono = struct
    type t = unit
    type time = Mtime.t
    let now () = clock (); Eio.Time.Mono.now real
    let sleep_until () due =
      clock ();
      sleep (Float.to_int (Float.round (Mtime.Span.to_float_ns (Mtime.span (Eio.Time.Mono.now real) due) /. 1e9)));
      Eio.Time.Mono.sleep_until real due
  end in
  let module Wall = struct
    type t = unit
    type time = float
    let now () = wall (); Eio.Time.now real_wall
    let sleep_until () due = wall (); Eio.Time.sleep_until real_wall due
  end in
  let manager = Eio.Resource.T (Noted.{ real = Eio.Stdenv.process_mgr env; note = start },
                                Eio_unix.Process.Pi.mgr_unix (module Noting_manager)) in
  Eio_unix.Stdenv.override env ~process_mgr:manager ~mono_clock:(Eio.Resource.T ((), Eio.Time.Pi.clock (module Mono)))
    ~clock:(Eio.Resource.T ((), Eio.Time.Pi.clock (module Wall)))

(* {2 The stand-in guard} *)

let read file = In_channel.with_open_bin file In_channel.input_all
let write file text = Out_channel.with_open_bin file (fun out -> output_string out text)

type place = { file : string -> string; installation : string list -> I.Installation.t }

(* What it does stands in the file [way]: [finish]; [hold], which finishes once
   the file [go] exists; [broken], without a ready byte; [lost], without a record. *)
let with_guard use =
  let directory = Filename.temp_dir "fw-process-world-" "" in
  let file name = Filename.concat directory name in
  Fun.protect ~finally:(fun () ->
    Unix.rmdir (file "work");
    Array.iter (fun name -> Sys.remove (file name)) (Sys.readdir directory); Unix.rmdir directory) @@ fun () ->
  Unix.mkdir (file "work") 0o700;
  Unix.chmod (file "work") 0o500;
  write (file "tool") "";
  write (file "way") "finish";
  write (file "guard") (Printf.sprintf {|#!/bin/sh
place='%s'
way=`/bin/cat "$place/way"`
[ "$way" = broken ] && exit 1
printf R >&4
/bin/dd bs=1 count=12 <&3 >/dev/null 2>&1
[ "$way" = lost ] && exit 1
if [ "$way" = hold ]; then
  : > "$place/held"
  until [ -e "$place/go" ]; do /bin/sleep 0.01; done
fi
/bin/cat >/dev/null
printf out
printf 'v1 exited 0 alone ended group_clean\n' >&4
|} directory);
  Unix.chmod (file "guard") 0o500;
  let opened = ref [] in
  let program () =
    let descriptor = Unix.openfile (file "tool") [Unix.O_RDONLY; Unix.O_CLOEXEC] 0 in
    opened := descriptor :: !opened;
    Ok (I.Installation.program ~path:(file "tool") ~descriptor (Unix.fstat descriptor)) in
  let installation names =
    I.Installation.make ~guard:(Option.get (I.Installation.guard (file "guard")))
      (Option.get (I.Installation.directory (file "work"))) I.Installation.Group
      (List.map (fun name -> name, program ()) names) in
  Fun.protect ~finally:(fun () -> List.iter Unix.close !opened) (fun () -> use { file; installation })

(* {2 Runs} *)

let declare ?(max_concurrent = 4) name =
  Result.get_ok (P.declare ~name ~args:I.Args.(positional (text Word ~max_bytes:20) empty) ~argv0:"zero"
    ~effect_kind:P.Read_only ~max_concurrent
    ~limits:{ max_stdin = 8; max_stdout = 64; max_stderr = 0; cpu_seconds = 1; file_bytes = 0; open_files = 8;
              address_space = 64 * 1024 * 1024 }
    ~timeouts:{ idle_ms = 60_000; total_ms = 60_000 } ())

let within env f = match Eio.Time.with_timeout (Eio.Stdenv.clock env) 60. (fun () -> Ok (f ())) with
  | Ok value -> value
  | Error `Timeout -> Alcotest.fail "no end within 60 s"

let with_runner ?world ?process_slots ?(environment = Framework_core.Configuration.Test) ?(cap = 16) env place programs use =
  let registry = Result.get_ok (I.Registry.make ~max_concurrent:cap (List.map (fun p -> P.Program p) programs)) in
  let names = List.map (fun p -> (P.declaration p).name) programs in
  R.with_runner env ~environment ~registry ~installation:(place.installation names) ?world ?process_slots use

let code = function Ok (r : R.result) -> Printf.sprintf "ok %d %S" r.exit_status r.stdout | Error e -> I.Error.code e
let run ?(stdin = "") ?(value = "word") ?(scope = I.Scope.ambient) runner program =
  code (R.run runner scope (P.invoke ~stdin program value))

let world ?(starting = fun _ _ -> ()) ?(refused = ignore) env () = R.{ env; limiting = (fun _ clock -> clock); starting; refused }
let show (declared : P.declaration) recorded =
  Printf.sprintf "%s [%s] %S" declared.name (String.concat "; " (P.Recorded.arguments recorded)) (P.Recorded.input recorded)

(* Each run is described just before its guard is started, in the domain of the
   run, and also when the guard then breaks at once. *)
let test_told () =
  Eio_main.run @@ fun env ->
  within env @@ fun () ->
  with_guard @@ fun place ->
  let events = ref [] and domains = ref [] in
  let note event = events := event :: !events in
  let world = world (noting ~start:(fun () -> note "start") (env :> Eio_unix.Stdenv.base))
      ~starting:(fun declared recorded -> domains := Domain.self () :: !domains; note (show declared recorded)) in
  let tool = declare "tool" and other = declare "other" in
  with_runner ~world env place [tool; other] @@ fun runner ->
  Alcotest.(check string) "a run" "ok 0 \"out\"" (run ~stdin:"input" ~value:"one" runner tool);
  write (place.file "way") "broken";
  Alcotest.(check string) "a guard that breaks" "guard_broken" (run ~value:"two" runner other);
  write (place.file "way") "finish";
  let elsewhere = Eio.Domain_manager.run (Eio.Stdenv.domain_mgr env) (fun () ->
    Alcotest.(check string) "from another domain" "ok 0 \"out\"" (run ~value:"three" runner tool); Domain.self ()) in
  Alcotest.(check (list string)) "each run, then its guard"
    ["tool [one] \"input\""; "start"; "other [two] \"\""; "start"; "tool [three] \"\""; "start"] (List.rev !events);
  Alcotest.(check bool) "in the domain of the run" true
    (List.rev !domains = [Domain.self (); Domain.self (); elsewhere] && elsewhere <> Domain.self ())

(* Nothing is told of a run that is refused before its guard would be started. *)
let test_not_told () =
  Eio_main.run @@ fun env ->
  within env @@ fun () ->
  let refused name expected ?environment ?stdin ?value ?scope ?(asked = Fun.id) ?(before = fun _ _ -> ())
      ?(closed = false) () =
    with_guard @@ fun place ->
    let events = ref [] in
    let world = world (noting ~start:(fun () -> events := "start" :: !events) (env :> Eio_unix.Stdenv.base))
        ~starting:(fun _ _ -> events := "told" :: !events) ~refused:(fun _ -> events := "refused" :: !events) in
    let tool = declare "tool" in
    let check runner = Alcotest.(check string) name expected (run ?stdin ?value ?scope runner (asked tool)) in
    let runner = with_runner ~world ?environment env place [tool] (fun runner ->
      before place runner; if not closed then check runner; runner) in
    if closed then check runner;
    Alcotest.(check (list string)) (name ^ ": nothing told or started") [] !events in
  refused "another program" "program_unknown" ~asked:(fun _ -> declare "tool") ();
  refused "a closed runner" "program_disabled:guard_refused" ~closed:true ();
  refused "a disabled program" "program_disabled:changed"
    ~before:(fun _ runner -> I.Installation.disable (R.installation runner) "tool" I.Error.Changed) ();
  refused "a changed file" "program_disabled:changed" ~before:(fun place _ -> write (place.file "tool") "x") ();
  refused "no grant" "grant_required" ~environment:Framework_core.Configuration.Production ();
  refused "a scope without it" "grant_refused" ~scope:(I.Scope.Privileged.declared ["other"]) ();
  refused "an argument" "argument_refused" ~value:"no word" ();
  refused "an input" "input_too_large" ~stdin:"123456789" ();
  (* A run beside one that has the only slot, of the program or of the process. *)
  List.iter (fun (max_concurrent, cap) ->
    with_guard @@ fun place ->
    let told = ref 0 and tool = declare ~max_concurrent "tool" in
    write (place.file "way") "hold";
    with_runner ~world:(world (env :> Eio_unix.Stdenv.base) ~starting:(fun _ _ -> incr told)) ~cap env place [tool] @@ fun runner ->
    let one, other = Eio.Fiber.pair (fun () -> run runner tool) (fun () ->
      while not (Sys.file_exists (place.file "held")) do Eio.Time.sleep (Eio.Stdenv.clock env) 0.01 done;
      let code = run runner tool in write (place.file "go") ""; code) in
    Alcotest.(check (list string)) "two runs, one slot" ["ok 0 \"out\""; "overloaded"] [one; other];
    Alcotest.(check int) "only the first is told" 1 !told) [1, 16; 4, 1]

(* The check just before the start tells what it refuses, once and in the domain of
   the run, and nothing is told of a run that starts or whose guard breaks, before
   or after the start. The change comes after the first check: [starting] makes it. *)
let test_refused () =
  Eio_main.run @@ fun env ->
  within env @@ fun () ->
  let check name expected ?(way = "finish") ?raises ?(held = 0) told change =
    with_guard @@ fun place ->
    write (place.file "way") way;
    let events = ref [] and installation = ref None in
    let refused error =
      events := (I.Error.code error, Domain.self ()) :: !events; if raises <> None then failwith "refused" in
    let starting _ _ = change place (Option.get !installation) in
    let tool = declare "tool" in
    let world = world (env :> Eio_unix.Stdenv.base) ~starting ~refused in
    (* The run without a record keeps its slot, which must not be one of this process. *)
    with_runner ~world ~process_slots:(Atomic.make 0) env place [tool] @@ fun runner ->
    installation := Some (R.installation runner);
    let result, domain = Eio.Domain_manager.run (Eio.Stdenv.domain_mgr env) (fun () -> run runner tool, Domain.self ()) in
    Alcotest.(check string) name expected result;
    Alcotest.(check bool) (name ^ ": told") true (!events = List.map (fun code -> code, domain) told);
    Alcotest.(check int) (name ^ ": slots") held (R.slots_held runner "tool") in
  let disabled = "program_disabled:changed" in
  let change place _ = write (place.file "tool") "x" in
  check "a changed file" disabled [disabled] change;
  check "a disabled program" "program_disabled:cleanup_unconfirmed" ["program_disabled:cleanup_unconfirmed"]
    (fun _ installation -> I.Installation.disable installation "tool" I.Error.Cleanup_unconfirmed);
  check "it raises" "guard_broken" ~raises:() [disabled] change;
  check "a good run" "ok 0 \"out\"" [] (fun _ _ -> ());
  check "a guard that breaks" "guard_broken" ~way:"broken" [] (fun _ _ -> ());
  check "no record" "cleanup_unconfirmed" ~way:"lost" ~held:1 [] (fun _ _ -> ())

(* A run takes everything from a world of its own and nothing from the
   environment that [with_runner] was given; without a world, from that one. *)
let test_environment () =
  Eio_main.run @@ fun env ->
  within env @@ fun () ->
  with_guard @@ fun place ->
  let base = (env :> Eio_unix.Stdenv.base) and tool = declare "tool" in
  let counted () =
    let starts = ref 0 and clock = ref 0 and wall = ref 0 in
    let up counter () = incr counter in
    (fun () -> [!starts; min 1 !clock; min 1 !wall]), noting base ~start:(up starts) ~clock:(up clock) ~wall:(up wall) in
  let uses = Alcotest.(list int) in
  let given, outside = counted () and worlds = ref [] in
  let make () = let seen, env = counted () in worlds := seen :: !worlds; world env () in
  with_runner ~world:make outside place [tool] (fun runner ->
    Alcotest.(check int) "no world before a run" 0 (List.length !worlds);
    let one, other = Eio.Fiber.pair (fun () -> run runner tool) (fun () -> run runner tool) in
    Alcotest.(check (list string)) "two runs" ["ok 0 \"out\""; "ok 0 \"out\""] [one; other]);
  Alcotest.(check (list uses)) "a world for each" [[1; 1; 1]; [1; 1; 1]] (List.map (fun seen -> seen ()) !worlds);
  Alcotest.(check uses) "nothing from outside" [0; 0; 0] (given ());
  with_runner outside place [tool] (fun runner -> Alcotest.(check string) "a run" "ok 0 \"out\"" (run runner tool));
  Alcotest.(check uses) "the default" [1; 1; 1] (given ());
  let waits = ref [] in
  let given = noting base ~sleep:(fun seconds -> if seconds > 10 then waits := seconds :: !waits) in
  with_runner given place [tool] (fun runner -> Alcotest.(check string) "a run" "ok 0 \"out\"" (run runner tool));
  Alcotest.(check uses) "it waits there for its idle and total limits" [60; 60] !waits

let test_slots () =
  Eio_main.run @@ fun env ->
  within env @@ fun () ->
  with_guard @@ fun place ->
  let tool = declare "tool" in
  (* A run of [one] waits while [use] looks at the counters. *)
  let during one use =
    write (place.file "way") "hold";
    List.iter (fun name -> if Sys.file_exists (place.file name) then Sys.remove (place.file name)) ["held"; "go"];
    let result, () = Eio.Fiber.pair (fun () -> run one tool) (fun () ->
      while not (Sys.file_exists (place.file "held")) do Eio.Time.sleep (Eio.Stdenv.clock env) 0.01 done;
      write (place.file "way") "finish";
      Fun.protect ~finally:(fun () -> write (place.file "go") "") use) in
    Alcotest.(check string) "the run that waited" "ok 0 \"out\"" result in
  let held name expected = Alcotest.(check int) name expected (R.process_slots_held ()) in
  let own = Atomic.make 0 in
  let runner ?process_slots use = with_runner ?process_slots ~cap:1 env place [tool] use in
  runner (fun first -> runner (fun second -> runner ~process_slots:own (fun apart ->
    during first (fun () ->
      held "a run of the first" 1;
      Alcotest.(check string) "the second shares its counter" "overloaded" (run second tool);
      Alcotest.(check string) "the third does not" "ok 0 \"out\"" (run apart tool));
    during apart (fun () ->
      held "a run with its own counter" 0;
      Alcotest.(check int) "is counted there" 1 (Atomic.get own);
      Alcotest.(check string) "and not in the way" "ok 0 \"out\"" (run first tool);
      (* The cap holds for it too, and what is refused is given back there. *)
      runner ~process_slots:own (fun beside ->
        Alcotest.(check string) "another runner with that counter" "overloaded" (run beside tool));
      Alcotest.(check int) "one is still held" 1 (Atomic.get own);
      held "none of the process" 0))));
  held "all given back" 0;
  Alcotest.(check int) "also there" 0 (Atomic.get own);
  (* An unconfirmed cleanup keeps its slot where it was counted. *)
  write (place.file "way") "lost";
  runner ~process_slots:own (fun runner -> Alcotest.(check string) "lost" "cleanup_unconfirmed" (run runner tool));
  Alcotest.(check int) "kept in the own counter" 1 (Atomic.get own);
  held "not in that of the process" 0;
  runner (fun runner -> Alcotest.(check string) "lost" "cleanup_unconfirmed" (run runner tool));
  held "by default in that of the process" 1;
  Alcotest.(check int) "and only there" 1 (Atomic.get own)

(* The facade and the bootstrap have no way to give one of the new arguments. *)
let words text =
  String.split_on_char ' ' (String.map (function 'a' .. 'z' | 'A' .. 'Z' | '0' .. '9' | '_' as c -> c | _ -> ' ') text)
let test_unnamed () =
  let named file word = List.mem word (words (read file)) in
  let engine = ["world"; "process_slots"; "Recorded"; "limiting"] in
  Alcotest.(check (list string)) "the engine names them" engine
    (List.filter (named "../../lib/process/internal/runner.mli") engine);
  List.iter (fun file ->
    Alcotest.(check (list string)) file [] (List.filter (named file) ("recorded" :: engine)))
    ["../../lib/process/framework_process.ml"; "../../lib/process/framework_process.mli";
     "../../lib/process_guard/framework_process_bootstrap.ml"; "../../lib/process_guard/framework_process_bootstrap.mli"]

let () = Alcotest.run "process world"
  ["world", [Alcotest.test_case "told of each run" `Quick test_told;
             Alcotest.test_case "not told of a refused run" `Quick test_not_told;
             Alcotest.test_case "told of a late refusal" `Quick test_refused;
             Alcotest.test_case "the environment of a run" `Quick test_environment;
             Alcotest.test_case "the counter of the process" `Quick test_slots;
             Alcotest.test_case "facade and bootstrap" `Quick test_unnamed]]
