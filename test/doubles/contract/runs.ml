(* outbound-03 Task 5: the cases of the process double, once. Each case says which
   programs run and how each run ends. [step] makes that a step of the double, and
   [peer] the program or the stand-in guard that does it. Both sides then make the
   same runs and print the same lines, which test_runs.py compares.

     runs plan           the table and the cases, for the test
     runs double SPEC    the case on the double
     runs real SPEC      the case on the real runner

   SPEC is a JSON file: the case, the tag of its programs and, for the real side,
   the operator's files. *)
open Common
module Fake = Framework_process_fake
module I = Framework_process_internal
module P = I.Program
module A = I.Args
module R = I.Runner
module Er = I.Error

(* {2 What a run gets} *)

(* What the fixture does of itself. [spoken] says it for the double, and the real
   side shows whether that is true. *)
type program =
  | Say of { out : string; err : string; status : int }
  | Cat of { both : bool }           (* its input on the output, and on both *)
  | Echo of string list              (* its arguments, each after its length in 4 bytes; "TAG" is the tag *)
  | Fill of { out : int; err : int }
  | Exit of int                      (* without a look at its input *)

type answer =
  | Finish of program
  | Fault of Fake.fault
  | Guard_killed  (* [Guard_breaks_after_start], another way to it *)

let base_name = "tool"
let echoed ~tag words = List.map (fun word -> if word = "TAG" then tag else word) words
let spoken ~argv0 ~tag ~input = function
  | Say { out; err; status } -> out, err, status
  | Cat { both } -> input, (if both then input else ""), 0
  | Echo words ->
      String.concat "" (List.map (fun word ->
        let size = Bytes.create 4 in
        Bytes.set_int32_be size 0 (Int32.of_int (String.length word)); Bytes.to_string size ^ word)
        (Option.value argv0 ~default:base_name :: echoed ~tag words)), "", 0
  | Fill { out; err } -> String.make out 'o', String.make err 'e', 0
  | Exit status -> "", "", status

(* {2 The table of spec section 5}

   Matches without a wildcard, so a new constructor does not compile before it has a
   row and a counterpart. test_runs.py also reads the constructors from the
   interface, so none can be missing from the list below. *)

type peer =
  | Fixture of (string -> string list)  (* guard_fixture.exe with these arguments, given the tag *)
  | Damaged                             (* a file that only begins like a program *)
  | Script of string                    (* in place of the guard *)
  | Killed_guard                        (* the real one, killed while the program runs *)

let fixture mode more = Fixture (fun tag -> mode :: tag :: more)
let number = string_of_int

let of_program = function
  | Say { out; err; status } -> fixture "say" [out; err; number status]
  | Cat { both } -> fixture "cat" (if both then ["errors"] else [])
  | Echo words -> Fixture (fun tag -> echoed ~tag words)
  | Fill { out; err } -> fixture "fill" [number out; number err]
  | Exit status -> fixture "exit" [number status]

let of_answer = function
  | Finish program -> "finish", of_program program, "guard_fixture"
  | Fault fault -> (match fault with
      | Fake.Guard_breaks_before_start -> "Guard_breaks_before_start", Script "sys.exit(14)", "a guard that ends without its ready byte"
      | Guard_breaks_after_start -> "Guard_breaks_after_start", Script "ready(); frame()", "a guard that ends without a record"
      | Start_fails -> "Start_fails", Damaged, "a file that only begins like a program"
      | Killed_by signal -> "Killed_by", fixture "signal" [number signal], "guard_fixture, which sends itself the signal"
      | Silent_after text ->
          assert (text = String.make (String.length text) 'o');
          "Silent_after", fixture "fill" [number (String.length text); "0"; "stay"], "guard_fixture, which then only waits"
      | Drips -> "Drips", fixture "slow" [], "guard_fixture, a byte each 50 ms"
      | Leaves_children -> "Leaves_children", fixture "tree" ["exit"; "child"], "guard_fixture, whose child stays")
  | Guard_killed -> "Guard_breaks_after_start", Killed_guard, "the real guard, killed"

let state_of = function Fixture _ | Damaged -> Real | Script _ | Killed_guard -> Stand_in

let table =
  List.map (fun answer -> let step, peer, counterpart = of_answer answer in { step; state = state_of peer; counterpart })
    (Finish (Exit 0) :: List.map (fun fault -> Fault fault)
       Fake.[Guard_breaks_before_start; Guard_breaks_after_start; Start_fails; Killed_by 9; Silent_after ""; Drips; Leaves_children])

(* {2 Cases} *)

(* A program and its runs, one after the other. [answers] holds one for each run that
   gets as far as a guard. *)
type tool = {
  program : string -> P.packed * (string -> P.invocation);  (* given the tag; and the input *)
  inputs : string list; answers : answer list }
(* [gives]: what each run ends with, on both sides. *)
type case = {
  name : string; tools : tool list; gives : string list; scope : I.Scope.t;
  at_once : bool  (* the programs run beside each other: what the observer is told and the
                     records are then compared in no order *) }

let declare ?argv0 ?(exits = [0]) ?(stdin = 1 lsl 20) ?(stdout = 1 lsl 20) ?(stderr = 65536) ?(idle = 20_000) ?(total = 30_000)
    ~effect_kind name args =
  Result.get_ok (P.declare ~name ~args ?argv0 ~accepted_exits:exits ~effect_kind ~max_concurrent:1
    ~limits:{ max_stdin = stdin; max_stdout = stdout; max_stderr = stderr; cpu_seconds = 20; file_bytes = 0; open_files = 64;
              address_space = 1024 * 1024 * 1024 }
    ~timeouts:{ idle_ms = idle; total_ms = total } ())

let words_of tag = function
  | [] -> ["echo"; tag]
  | answer :: _ -> (match of_answer answer with
      | _, Fixture words, _ -> words tag
      | _, Damaged, _ | _, Script _, _ -> ["echo"; tag]
      | _, Killed_guard, _ -> ["silent"; tag])

(* Its words are what the counterpart of its answers needs, which is one for all runs. *)
let tool ?argv0 ?exits ?stdin ?stdout ?stderr ?idle ?total ?(inputs = [""]) effect_kind answers =
  { inputs; answers;
    program = (fun tag ->
      let words = words_of tag answers in
      assert (List.for_all (fun answer -> words_of tag [answer] = words) answers);
      (* Words with a space or none at all are no literals, so these are values. *)
      let name = match effect_kind with P.Read_only -> "reader" | P.Effectful -> "writer" in
      let make args = declare ?argv0 ?exits ?stdin ?stdout ?stderr ?idle ?total ~effect_kind name args in
      let value rest = A.positional (A.text A.Unrestricted_line ~max_bytes:1000) rest in
      match words with
      | [a; b] -> let p = make (value (value A.empty)) in P.Program p, fun stdin -> P.invoke ~stdin p a b
      | [a; b; c] -> let p = make (value (value (value A.empty))) in P.Program p, fun stdin -> P.invoke ~stdin p a b c
      | [a; b; c; d] ->
          let p = make (value (value (value (value A.empty)))) in P.Program p, fun stdin -> P.invoke ~stdin p a b c d
      | [a; b; c; d; e] ->
          let p = make (value (value (value (value (value A.empty))))) in P.Program p, fun stdin -> P.invoke ~stdin p a b c d e
      | _ -> failwith "contract case: a number of words") }

let case ?(scope = I.Scope.ambient) ?(at_once = false) name tools gives = { name; tools; gives; scope; at_once }

(* Once for a program that only reads and once for one with an effect. *)
let both ?exits ?stdin ?stdout ?stderr ?idle ?total ?(inputs = [""]) name answers reader writer =
  let tool kind = tool ?exits ?stdin ?stdout ?stderr ?idle ?total ~inputs kind answers in
  case name [tool P.Read_only; tool P.Effectful] (reader @ writer)
let one ?argv0 ?exits ?stdin ?stdout ?stderr ?idle ?total ?inputs name answers gives =
  case name [tool ?argv0 ?exits ?stdin ?stdout ?stderr ?idle ?total ?inputs P.Read_only answers] gives
let unknown = ["outcome_unknown"]

let typed =
  let program tag =
    let p = declare ~argv0:"other" ~effect_kind:P.Read_only "reader"
        A.(literal "echo" (positional (text Word ~max_bytes:100) (flag "--all" (flag "--none" (option "--level" (int ~min:1 ~max:9)
          (option_pair "--kind" (choice [`A, "a-kind"; `B, "b-kind"]) (terminator (positional (text Line ~max_bytes:40) empty)))))))) in
    P.Program p, fun stdin -> P.invoke ~stdin p tag true false 7 `B (if stdin = "" then "h\xc3\xa9 llo" else "a/b") in
  { name = "typed arguments"; scope = I.Scope.ambient; at_once = false; gives = ["0 109 bytes"; "argument_refused"];
    tools = [{ program; inputs = [""; "refused"];
              answers = [Finish (Echo ["echo"; "TAG"; "--all"; "--level=7"; "--kind"; "b-kind"; "--"; "h\xc3\xa9 llo"])] }] }

let says out err status = Finish (Say { out; err; status })
let text = "a line of input\nand another \x00\x01\xff\n"
let mib = 1 lsl 20
let cases = [
  both "a program that ends" [says "some words" "a complaint" 0] ["0 \"some words\""] ["0 \"some words\""] ~inputs:["read to the end"];
  one "a declared status" [says "out" "err" 3] ["3 \"out\""] ~exits:[0; 3];
  both "a status that is not declared" [says "out" "err" 4] ["exit_refused 4"] unknown ~exits:[0; 3];
  one "the largest status" [Finish (Exit 255)] ["255 \"\""] ~exits:[255];
  one "input that comes back" (List.init 3 (fun _ -> Finish (Cat { both = true })))
    ["0 \"\""; Printf.sprintf "0 %S" text; "0 60000 bytes"] ~inputs:[""; text; String.make 60_000 'i'];
  one "input at its cap and beyond" [Finish (Cat { both = false })] ["0 1048576 bytes"; "input_too_large"]
    ~inputs:[String.make mib 'i'; String.make (mib + 1) 'i'];
  one "input that is not read" [Finish (Exit 0)] ["0 \"\""] ~inputs:[String.make mib 'i'];
  both "output at both caps" [Finish (Fill { out = 100_000; err = 3000 })] ["0 100000 bytes"] ["0 100000 bytes"]
    ~stdout:100_000 ~stderr:3000;
  both "output beyond its cap" [Finish (Fill { out = 100_001; err = 0 })] ["output_too_large"] unknown ~stdout:100_000;
  both "errors beyond their cap" [Finish (Fill { out = 0; err = 3001 })] ["output_too_large"] unknown ~stderr:3000;
  one "the first word" [Finish (Echo ["echo"; "a b"; "c"])] [{|0 "\000\000\000\005named\000\000\000\004echo\000\000\000\003a b\000\000\000\001c"|}] ~argv0:"named";
  one "the first word of a declaration without one" [Finish (Echo ["echo"; "a"])]
    [{|0 "\000\000\000\004tool\000\000\000\004echo\000\000\000\001a"|}];
  typed;
  both "signal 1" [Fault (Fake.Killed_by 1)] ["signaled"] unknown;
  both "signal 9" [Fault (Fake.Killed_by 9)] ["signaled"] unknown;
  both "signal 15" [Fault (Fake.Killed_by 15)] ["signaled"] unknown;
  both "a program that cannot be executed" [Fault Fake.Start_fails] ["start_failed"] ["start_failed"];
  both "silence" [Fault (Fake.Silent_after ""); Fault (Fake.Silent_after "")] ["timeout:idle"; "timeout:idle"] (unknown @ unknown)
    ~idle:300 ~inputs:[""; "input"];
  both "silence after output" [Fault (Fake.Silent_after "ooo")] ["timeout:idle"] unknown ~idle:300;
  both "silence after output beyond its cap" [Fault (Fake.Silent_after (String.make 11 'o'))] ["output_too_large"] unknown ~stdout:10;
  both "silence until the total limit" [Fault (Fake.Silent_after "ooo")] ["timeout:total"] unknown ~total:500;
  both "drips" [Fault Fake.Drips] ["timeout:total"] unknown ~total:500;
  both "a child that stays" [Fault Fake.Leaves_children] ["left_children"] unknown;
  both "a guard that breaks before the start" (List.init 2 (fun _ -> Fault Fake.Guard_breaks_before_start))
    ["guard_broken"; "guard_broken"] ["guard_broken"; "guard_broken"] ~inputs:[""; ""];
  both "a guard that breaks after the start" [Fault Fake.Guard_breaks_after_start]
    ["cleanup_unconfirmed"; "program_disabled:cleanup_unconfirmed"] ["cleanup_unconfirmed"; "program_disabled:cleanup_unconfirmed"]
    ~inputs:[""; ""];
  one "a guard that is killed" [Guard_killed] ["cleanup_unconfirmed"; "program_disabled:cleanup_unconfirmed"] ~inputs:[""; ""];
  (* The reader starts first and only its idle limit ends it. The writer's first run has
     those 5 s to end beside it, which test_runs.py demands. *)
  case "runs at once" ~at_once:true
    [tool P.Read_only [Fault (Fake.Silent_after "ooo")] ~idle:5000; tool P.Effectful [says "out" "err" 0; says "out" "err" 0] ~inputs:["a"; "b"]]
    ["timeout:idle"; "0 \"out\""; "0 \"out\""];
  case "a scope without the program" ~scope:(I.Scope.Privileged.declared ["writer"])
    [tool P.Read_only [] ~inputs:[""]; tool P.Effectful [says "out" "err" 0]] ["grant_refused"; "0 \"out\""];
]

(* {2 What the test is told} *)

let peers tool = List.map (fun answer -> let _, peer, _ = of_answer answer in peer) tool.answers

let plan () =
  let planned case =
    let answers = List.concat_map (fun tool -> tool.answers) case.tools and all = List.concat_map peers case.tools in
    let guards = List.sort_uniq compare (List.filter_map (function
      | Script script -> Some ["kind", `String "script"; "script", `String script]
      | Killed_guard -> Some ["kind", `String "killed"]
      | Fixture _ | Damaged -> None) all) in
    let guard = match guards with
      | [] -> ["kind", `String "real"] | [guard] when List.for_all (fun peer -> state_of peer = Stand_in) all -> guard
      | _ -> failwith (case.name ^ ": one installation has one guard") in
    let file tool =
      let P.Program p, _ = tool.program "tag" in
      (P.declaration p).name, `String (if List.mem true (List.map (function Damaged -> true | Fixture _ | Script _ | Killed_guard -> false)
        (peers tool)) then "damaged" else "fixture") in
    `Assoc ["name", `String case.name; "at_once", `Bool case.at_once; "gives", strings case.gives; "guard", `Assoc guard;
            "programs", `Assoc (List.map file case.tools);
            "rows", strings (List.sort_uniq compare (List.map (fun answer -> let step, _, _ = of_answer answer in step) answers))] in
  say ["table", `List (List.map row_json table); "cases", `List (List.map planned cases)]

(* {2 Both sides} *)

let cleanup = function R.Tree_clean -> `String "tree" | R.Group_clean -> `String "group"

let summary = function
  | Ok (r : R.result) -> Printf.sprintf "%d %s" r.exit_status (short r.stdout)
  | Error (Er.Exit_refused status) -> Printf.sprintf "exit_refused %d" status
  | Error error -> Er.code error

(* Everything of a result but [duration_ms]. *)
let detail = function
  | Ok (r : R.result) ->
      `Assoc ["status", `Int r.exit_status; "stdout", shown r.stdout; "stderr", shown r.stderr; "cleanup", cleanup r.cleanup]
  | Error (Er.Exit_refused status) -> `Assoc ["error", `String "exit_refused"; "status", `Int status]
  | Error error -> `Assoc ["error", `String (Er.code error)]

let ending (e : R.run_end) =
  ["observed", `List [`String e.program; `String e.outcome; (match e.cleanup with None -> `Null | Some c -> cleanup c)]]

(* [observed]: the endings that are kept for the end of a case whose runs are at once. *)
let observing case =
  let observed = ref [] in
  observed, fun e -> if case.at_once then observed := ending e :: !observed else say (ending e)

let make_runs case observed programs runner =
  let runs tool (P.Program p, invoke) =
    let name = (P.declaration p).name in
    List.map (fun input ->
      say ["starting", `String name];
      let result = R.run runner case.scope (invoke input) in
      if case.at_once then say ["beside", `Int (R.running runner); "program", `String name];
      let line = ["run", `String name; "gives", `String (summary result); "result", detail result;
                  "held", `Int (R.slots_held runner name)] in
      if case.at_once then line else (say (line @ ["running", `Int (R.running runner)]); [])) tool.inputs in
  (if case.at_once then
     let lines = Eio.Fiber.List.map (fun (tool, program) -> runs tool program) (List.combine case.tools programs) in
     List.iter say (List.concat lines @ List.sort compare !observed)
   else List.iter2 (fun tool program -> ignore (runs tool program : _ list)) case.tools programs);
  say ["running at the end", `Int (R.running runner)]

let record ~name ~arguments ~input = `Assoc ["program", `String name; "arguments", strings arguments; "input", shown input]
let finish case ~before scope records =
  let records = if case.at_once then List.sort compare records else records in
  say ["scope", `String scope; "records", `List records; "descriptors", `Int (Descriptors.count () - before)]

let registered programs = Result.get_ok (I.Registry.make (List.map fst programs))

let double env case tag =
  let programs = List.map (fun tool -> tool.program tag) case.tools in
  let step (P.Program p, _) input answer = match answer with
    | Finish program ->
        let stdout, stderr, status = spoken ~argv0:(P.declaration p).argv0 ~tag ~input program in
        Fake.finish ~stdout ~stderr ~status p
    | Fault fault -> Fake.fail fault p
    | Guard_killed -> Fake.fail Fake.Guard_breaks_after_start p in
  let steps tool program =
    List.mapi (fun index answer -> step program (List.nth tool.inputs index) answer) tool.answers in
  let observed, on_end = observing case in
  let before = Descriptors.count () in
  let scope, runs = match Fake.with_runner env ~on_end (registered programs) (List.concat (List.map2 steps case.tools programs))
      (make_runs case observed programs) with
    | Ok ((), runs) -> "ok", runs
    | Error Fake.Not_test_environment -> "not a test environment", [] | Error Fake.Invalid_script -> "invalid script", []
    | Error (Fake.Unexpected_call name) -> "unexpected: " ^ name, []
    | Error (Fake.Steps_left names) -> "left: " ^ String.concat " " names, [] in
  finish case ~before scope (List.map (fun run -> record ~name:(Fake.name run) ~arguments:(Fake.arguments run) ~input:(Fake.input run)) runs)

(* As Framework_process_testing.with_runner, with a [world] that only notes. *)
let real env case tag spec =
  let programs = List.map (fun tool -> tool.program tag) case.tools in
  let registry = registered programs and records = ref [] in
  let settings = Result.get_ok (Framework_process_startup.settings ~guard:(string "guard" spec) ~work_directory:(string "work" spec)
      ~program_file:(string "file" spec)) in
  let world () = R.{ env; limiting = (fun _ clock -> clock); refused = ignore;
    starting = (fun declaration recorded -> records := record ~name:declaration.name ~arguments:(P.Recorded.arguments recorded)
      ~input:(P.Recorded.input recorded) :: !records) } in
  let environment = Framework_core.Configuration.Test in
  let observed, on_end = observing case in
  let before = Descriptors.count () in
  Framework_process_testing.with_started env ~environment ~guard_sha256:(string "sha256" spec) (Some settings) registry
    (fun started ->
      say ["states", `List (List.map (fun (s : Framework_process_startup.program_state) -> `String (s.name ^ match s.state with
        | Ok _ -> " enabled" | Error reason -> " disabled:" ^ Er.disabled_label reason)) started.states)];
      R.with_runner env ~environment ~registry ~installation:started.installation ~on_end ~world
        (make_runs case observed programs));
  finish case ~before "ok" (List.rev !records)

let () = match Array.to_list Sys.argv with
  | [_; "plan"] -> plan ()
  | [_; side; spec] ->
      let spec = configuration spec in
      let case = List.find (fun case -> case.name = string "case" spec) cases and tag = string "tag" spec in
      Eio_main.run (fun env ->
        say ["backend", `String (Eio.Stdenv.backend_id env)];
        let env = (env :> Eio_unix.Stdenv.base) in
        match side with
        | "double" -> double env case tag
        | "real" -> real env case tag spec
        | _ -> exit 2)
  | _ -> exit 2
