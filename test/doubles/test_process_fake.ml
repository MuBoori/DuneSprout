(* outbound-03 Task 4: the double of the process runner. The runs go through the
   production facade. The limits are 30 s and more, and no test waits for one in
   real time. *)
module Fake = Framework_process_fake
module P = Framework_process
module I = Framework_process_internal
module Er = P.Error
module Fiber = Eio.Fiber

let times = 50
let strings = Alcotest.(check (list string))
let text = Alcotest.(check string)
let number = Alcotest.(check int)
let open_descriptors = Descriptors.count

type 'f args = ('f, P.invocation) P.Args.t
let declare ?(effect_kind = P.Program.Read_only) ?argv0 ?accepted_exits ?(stdin = 200_000) ?(stdout = 70_000) ?(stderr = 1000)
    ?(idle = 30_000) ?(total = 60_000) ?(max_concurrent = 8) name (args : 'f args) =
  Result.get_ok (P.Program.declare ~name ~args ?argv0 ?accepted_exits ~effect_kind ~max_concurrent
    ~limits:{ max_stdin = stdin; max_stdout = stdout; max_stderr = stderr; cpu_seconds = 1; file_bytes = 0;
              open_files = 8; address_space = 64 * 1024 * 1024 }
    ~timeouts:{ idle_ms = idle; total_ms = total } ())
let tool ?effect_kind ?accepted_exits ?stdin ?stdout ?stderr ?idle ?total ?max_concurrent () =
  declare ?effect_kind ?accepted_exits ?stdin ?stdout ?stderr ?idle ?total ?max_concurrent "tool" P.Args.empty
let packed program = P.Program.Program program
let registry ?max_concurrent programs = Result.get_ok (P.Registry.make ?max_concurrent programs)

let error_text = function
  | Fake.Not_test_environment -> "not a test environment" | Fake.Invalid_script -> "invalid script"
  | Fake.Unexpected_call name -> "unexpected: " ^ name
  | Fake.Steps_left names -> "left: " ^ String.concat " " names

let scope env ?disabled ?on_end ?max_concurrent programs steps run =
  Result.map_error error_text (Fake.with_runner env ?disabled ?on_end (registry ?max_concurrent programs) steps run)
let good = function Ok value -> value | Error error -> Alcotest.fail error

let clean = match Sys.command "test \"$(uname)\" = Linux" with 0 -> P.Tree_clean | _ -> P.Group_clean
let show = function
  | Ok (r : P.result) ->
      let size text = if String.length text > 40 then Printf.sprintf "%d bytes" (String.length text) else Printf.sprintf "%S" text in
      Printf.sprintf "%d %s %s%s" r.exit_status (size r.stdout) (size r.stderr) (if r.cleanup = clean then "" else ", another cleanup")
  | Error (Er.Exit_refused status) -> Printf.sprintf "exit_refused %d" status
  | Error error -> Er.code error
let call ?(within = P.Scope.ambient) ?(input = "") runner program = P.run runner within (P.invoke ~stdin:input program)
let shown ?within ?input runner program = show (call ?within ?input runner program)
let ended (e : P.run_end) =
  e.program ^ " " ^ e.outcome ^ match e.cleanup with
  | None -> " unconfirmed" | Some cleanup -> if cleanup = clean then "" else " another cleanup"

(* One run: its result, what the observer was told, the programs of the records,
   and the error of the scope. *)
let one env ?disabled ?within ?input program steps =
  let told = ref [] and result = ref "" in
  let on_end e = told := ended e :: !told in
  match scope env ?disabled ~on_end [packed program] (List.map (fun step -> step program) steps)
          (fun runner -> result := shown ?within ?input runner program) with
  | Ok ((), runs) -> (!result :: List.rev !told) @ List.map Fake.name runs
  | Error error -> [!result; error]

(* The same each time, and no descriptor is left. *)
let each name expected run =
  let before = open_descriptors () in
  for n = 1 to times do strings (Printf.sprintf "%s, time %d" name n) expected (run ()) done;
  number (name ^ ": descriptors") before (open_descriptors ())

let ok program = Fake.finish ~stdout:"ok" ~status:0 program
let good_run = "0 \"ok\" \"\""
let silent program = Fake.fail (Fake.Silent_after "part") program

(* {2 Steps} *)

type outcome = Refused of string | Ended of string | Unconfirmed

(* What a [Read_only] program gets. The function without a wildcard makes a new
   fault fail to compile here. *)
let of_fault = function
  | Fake.Guard_breaks_before_start -> Refused "guard_broken"
  | Guard_breaks_after_start -> Unconfirmed
  | Start_fails -> Refused "start_failed"
  | Killed_by _ -> Ended "signaled"
  | Silent_after _ -> Ended "timeout:idle"
  | Drips -> Ended "timeout:total"
  | Leaves_children -> Ended "left_children"

let faults = Fake.[
  "breaks before the start", Guard_breaks_before_start; "breaks after the start", Guard_breaks_after_start;
  "start fails", Start_fails; "killed", Killed_by 9; "the first signal", Killed_by 1; "the last signal", Killed_by 127;
  "silent after nothing", Silent_after ""; "silent after a part", Silent_after "part"; "drips", Drips;
  "leaves children", Leaves_children ]

let test_steps env =
  let large = String.make 200_000 'i' in
  List.iter (fun (name, fault) -> List.iter (fun input -> List.iter (fun effect_kind ->
    let program = tool ~effect_kind () in
    let told code = [code; "tool " ^ code; "tool"] in
    let expected = match of_fault fault, effect_kind with
      | Refused "guard_broken", _ -> ["guard_broken"; "tool"]
      | Refused code, _ | Ended code, P.Program.Read_only -> told code
      | Ended _, P.Program.Effectful -> told "outcome_unknown"
      | Unconfirmed, _ -> ["cleanup_unconfirmed"; "tool cleanup_unconfirmed unconfirmed"; "tool"] in
    let name = Printf.sprintf "%s, %d bytes of input, %s" name (String.length input)
        (if effect_kind = P.Program.Read_only then "read only" else "effectful") in
    strings name expected (one env ~input program [Fake.fail fault]);
    (* Only an unconfirmed cleanup disables the program. *)
    let next = if of_fault fault = Unconfirmed then "program_disabled:cleanup_unconfirmed" else good_run in
    let steps = if of_fault fault = Unconfirmed then [Fake.fail fault program] else [Fake.fail fault program; ok program] in
    text (name ^ ", the next run") next
      (fst (good (scope env [packed program] steps (fun runner -> ignore (shown ~input runner program); shown runner program)))))
    [P.Program.Read_only; P.Program.Effectful]) [""; large]) faults;
  List.iter (fun effect_kind ->
    let program = tool ~effect_kind () in
    strings "finish" [good_run; "tool ok"; "tool"] (one env ~input:large program [ok]);
    strings "no step" ["guard_broken"; "unexpected: tool"] (one env program []))
    [P.Program.Read_only; P.Program.Effectful]

let test_finish env =
  let answer ?input program step = List.hd (one env ?input program [step]) in
  let finish ?stdout ?stderr status program = Fake.finish ?stdout ?stderr ~status program in
  let several = tool ~accepted_exits:[3; 0; 255] () in
  let effectful = tool ~effect_kind:P.Program.Effectful ~accepted_exits:[3] () in
  List.iter (fun status ->
    text (Printf.sprintf "accepted %d" status) (Printf.sprintf "%d \"o\" \"e\"" status)
      (answer several (finish ~stdout:"o" ~stderr:"e" status))) [0; 3; 255];
  List.iter (fun status ->
    text (Printf.sprintf "refused %d" status) (Printf.sprintf "exit_refused %d" status) (answer several (finish status));
    text "with an effect" "outcome_unknown" (answer effectful (finish status))) [1; 4; 254];
  (* The first accepted status, and not a refused one. *)
  text "children" "left_children" (answer (tool ~accepted_exits:[7] ()) (Fake.fail Fake.Leaves_children));
  let bytes n = String.make n 'b' in
  let check name expected ?(stdout = 70_000) ?(stderr = 1000) step =
    List.iter (fun input ->
      text name expected (answer ~input (tool ~stdout ~stderr ()) step);
      if expected = "output_too_large" then
        text (name ^ ", with an effect") "outcome_unknown"
          (answer ~input (tool ~effect_kind:P.Program.Effectful ~stdout ~stderr ()) step)) [""; bytes 200_000] in
  check "both at their caps" "0 70000 bytes 1000 bytes" (finish ~stdout:(bytes 70_000) ~stderr:(bytes 1000) 0);
  check "standard output over its cap" "output_too_large" (finish ~stdout:(bytes 70_001) 0);
  check "far over" "output_too_large" (finish ~stdout:(bytes 1_000_000) 0);
  check "standard error over its cap" "output_too_large" (finish ~stderr:(bytes 1001) 0);
  check "both far over" "output_too_large" (finish ~stdout:(bytes 300_000) ~stderr:(bytes 300_000) 0);
  check "before a refused status" "output_too_large" (finish ~stdout:(bytes 70_001) 1);
  check "caps of nothing" "0 \"\" \"\"" ~stdout:0 ~stderr:0 (finish 0);
  check "one byte over nothing" "output_too_large" ~stdout:0 ~stderr:0 (finish ~stdout:"b" 0);
  check "standard error larger than a pipe" "0 \"\" 65536 bytes" ~stderr:65_536 (finish ~stderr:(bytes 65_536) 0);
  check "silence at the cap" "timeout:idle" (Fake.fail (Fake.Silent_after (bytes 70_000)));
  check "silence over the cap" "output_too_large" (Fake.fail (Fake.Silent_after (bytes 70_001)));
  List.iter (fun stdout ->
    check (Printf.sprintf "drips within a cap of %d" stdout) "timeout:total" ~stdout (Fake.fail Fake.Drips)) [0; 1; 5; 70_000];
  text "whatever the bytes" "0 \"\\000\\255\\n\" \"\"" (answer several (finish ~stdout:"\000\255\n" 0))

(* The double speaks the words of the native guard, and the engine reads them. *)
let contains text part =
  let n = String.length part in
  let rec from i = i + n <= String.length text && (String.sub text i n = part || from (i + 1)) in from 0

let test_words _env =
  let read file = In_channel.with_open_bin file In_channel.input_all in
  let guard = read "../../lib/process_guard/native/guard.c"
  and double = read "../../lib/process/fake/framework_process_fake.ml" in
  List.iter (fun (guards, doubles) ->
    Alcotest.(check bool) (guards ^ ": the guard's") true (contains guard guards);
    Alcotest.(check bool) (doubles ^ ": the double's") true (contains double doubles))
    ["tell(\"R\", 1)", "4 \"R\""; "\"v1 %s %s %s %s\\n\"", "\"v1 %s %s %s %s\\n\""; "\"exited %d\"", "\"exited %d\"";
     "\"signaled %d\"", "\"signaled %d\""; "\"exec_failed\"", "\"exec_failed\""; "\"children\" : \"alone\"", "\"children\"";
     "\"alone\"", "\"alone\""; "\"ended\", \"stopped\", \"deadline\"", "\"ended\""; "\"stopped\"", "\"stopped\"";
     "\"deadline\"", "\"deadline\""; "\"tree_clean\"", "\"tree_clean\""; "\"group_clean\"", "\"group_clean\"" ]

(* {2 Every error} *)

let kind_of = function
  | Er.Program_unknown -> "Program_unknown" | Er.Program_disabled _ -> "Program_disabled" | Er.Overloaded -> "Overloaded"
  | Er.Argument_refused -> "Argument_refused" | Er.Input_too_large -> "Input_too_large"
  | Er.Grant_required -> "Grant_required" | Er.Grant_refused -> "Grant_refused" | Er.Guard_broken -> "Guard_broken"
  | Er.Start_failed -> "Start_failed" | Er.Exit_refused _ -> "Exit_refused" | Er.Signaled -> "Signaled"
  | Er.Timeout Er.Idle -> "Timeout Idle" | Er.Timeout Er.Total -> "Timeout Total"
  | Er.Output_too_large -> "Output_too_large" | Er.Left_children -> "Left_children"
  | Er.Outcome_unknown -> "Outcome_unknown" | Er.Cleanup_unconfirmed -> "Cleanup_unconfirmed"

(* A constructor that is new in [kind_of] and not in this list has no case below. *)
let kinds = [ "Program_unknown"; "Program_disabled"; "Overloaded"; "Argument_refused"; "Input_too_large"; "Grant_refused";
              "Guard_broken"; "Start_failed"; "Exit_refused"; "Signaled"; "Timeout Idle"; "Timeout Total";
              "Output_too_large"; "Left_children"; "Outcome_unknown"; "Cleanup_unconfirmed" ]

let reasons = Er.[ Not_configured; Program_file_invalid; Path_refused; Not_native; Name_refused; Digest_mismatch;
                   Guard_refused; Containment_unavailable; Changed; Cleanup_unconfirmed ]
let reason_number = function
  | Er.Not_configured -> 0 | Er.Program_file_invalid -> 1 | Er.Path_refused -> 2 | Er.Not_native -> 3 | Er.Name_refused -> 4
  | Er.Digest_mismatch -> 5 | Er.Guard_refused -> 6 | Er.Containment_unavailable -> 7 | Er.Changed -> 8
  | Er.Cleanup_unconfirmed -> 9

let test_errors env =
  let seen = ref [] in
  let note result = (match result with Error error -> seen := kind_of error :: !seen | Ok _ -> ()); show result in
  let check expected ?disabled ?(others = []) ?within ?input ?(asked = Fun.id) program steps =
    let result, runs = good (scope env ?disabled (packed program :: others) steps (fun runner ->
      call ?within ?input runner (asked program))) in
    text expected expected (note result);
    number (expected ^ ": runs") (List.length steps) (List.length runs) in
  let program = tool () and other = declare "other" P.Args.empty in
  check "program_unknown" ~asked:(fun _ -> tool ()) program [];
  Alcotest.(check (list int)) "every reason" (List.init 10 Fun.id) (List.map reason_number reasons);
  List.iter (fun reason ->
    check ("program_disabled:" ^ Er.disabled_label reason) ~disabled:[packed program, reason] program []) reasons;
  check good_run ~disabled:[packed other, Er.Changed] ~others:[packed other] program [ok program];
  check "input_too_large" ~input:(String.make 200_001 'i') program [];
  check good_run ~input:(String.make 200_000 'i') program [ok program];
  let typed = declare "typed" P.Args.(positional (int ~min:1 ~max:4) empty) in
  let result, _ = good (scope env [packed typed] [] (fun runner -> P.run runner P.Scope.ambient (P.invoke typed 5))) in
  text "a refused value" "argument_refused" (note result);
  (* The scopes of a reviewed registry. A grant is judged by the real wall clock. *)
  let now = Int64.of_float (Unix.gettimeofday () *. 1000.) in
  let granted seconds = I.Scope.Privileged.granted ~programs:["tool"] ~expires_ms:(Int64.add now (Int64.mul 1000L seconds)) in
  check "grant_refused" ~within:(I.Scope.Privileged.declared ["other"]) program [];
  check "grant_refused" ~within:(granted (-1L)) program [];
  check good_run ~within:(granted 3600L) program [ok program];
  check good_run ~within:(I.Scope.Privileged.declared ["tool"]) program [ok program];
  let fails expected fault = check expected program [Fake.fail fault program] in
  fails "guard_broken" Fake.Guard_breaks_before_start; fails "cleanup_unconfirmed" Fake.Guard_breaks_after_start;
  fails "start_failed" Fake.Start_fails; fails "signaled" (Fake.Killed_by 11); fails "timeout:idle" (Fake.Silent_after "");
  fails "timeout:total" Fake.Drips; fails "left_children" Fake.Leaves_children;
  check "exit_refused 1" program [Fake.finish ~status:1 program];
  check "output_too_large" program [Fake.finish ~stdout:(String.make 70_001 'o') ~status:0 program];
  let effectful = tool ~effect_kind:P.Program.Effectful () in
  check "outcome_unknown" effectful [silent effectful];
  (* A second run beside one that holds the only slot, of the program and of all. *)
  List.iter (fun (max_concurrent, all) ->
    let narrow = tool ~max_concurrent () in
    let (first, second), runs = good (scope env ~max_concurrent:all [packed narrow] [silent narrow] (fun runner ->
      Fiber.pair (fun () -> call runner narrow) (fun () -> call runner narrow))) in
    strings "one slot" ["timeout:idle"; "overloaded"] [note first; note second];
    number "one run" 1 (List.length runs)) [1, 8; 8, 1];
  (* [Grant_required] is given in production only, and the double always gives the
     engine [Test], where the ambient scope admits everything. *)
  strings "every constructor but Grant_required" (List.sort compare kinds) (List.sort_uniq compare !seen)

(* {2 The rules of a scope} *)

let test_invalid env =
  let program = tool () and twin = declare "twin" P.Args.empty and far = declare "far" P.Args.empty in
  let tried ?disabled steps =
    let called = ref false in
    match scope env ?disabled [packed program; packed twin] steps (fun _ -> called := true) with
    | Ok ((), runs) -> Printf.sprintf "ok, %d runs" (List.length runs)
    | Error error -> error ^ if !called then ", called" else "" in
  let refused name ?disabled steps = text name "invalid script" (tried ?disabled steps) in
  let valid name ?disabled steps =
    text name (if steps = [] then "ok, 0 runs" else "left: " ^ String.concat " " (List.map (fun _ -> "tool") steps) ^ ", called")
      (tried ?disabled steps) in
  valid "256 steps" (List.init 256 (fun _ -> ok program));
  refused "257 steps" (List.init 257 (fun _ -> ok program));
  refused "a step of a program that is not registered" [ok program; ok far];
  refused "of an equal declaration" [ok (tool ())];
  refused "a disabled one" ~disabled:[packed far, Er.Changed] [];
  List.iter (fun status -> refused (string_of_int status) [ok program; Fake.finish ~status program]) [-1; 256; max_int; min_int];
  List.iter (fun status -> valid (string_of_int status) [Fake.finish ~status program]) [0; 1; 255];
  List.iter (fun signal -> refused (Printf.sprintf "signal %d" signal) [Fake.fail (Fake.Killed_by signal) program])
    [0; -1; 128; Sys.sigkill];
  List.iter (fun signal -> valid (Printf.sprintf "signal %d" signal) [Fake.fail (Fake.Killed_by signal) program]) [1; 9; 127];
  refused "two reasons" ~disabled:[packed program, Er.Changed; packed twin, Er.Changed; packed program, Er.Not_native] [];
  valid "one reason twice, and another program's"
    ~disabled:[packed program, Er.Changed; packed twin, Er.Not_native; packed program, Er.Changed] []

exception Mine of string

(* The files go to a directory of the test, which shows what is left. *)
let with_temporary use =
  let kept = Filename.get_temp_dir_name () in
  let directory = Filename.temp_dir "fw-test-" "" in
  Filename.set_temp_dir_name directory;
  Fun.protect (fun () -> use directory) ~finally:(fun () ->
    Filename.set_temp_dir_name kept;
    ignore (Sys.command (Filename.quote_command "chmod" ["-R"; "u+rwx"; directory]) : int);
    ignore (Sys.command (Filename.quote_command "rm" ["-rf"; directory]) : int))
let listed directory = List.sort compare (Array.to_list (Sys.readdir directory))

let test_scope env =
  with_temporary @@ fun temporary ->
  let program = tool () and other = declare "other" P.Args.empty in
  let within ?on_end steps run = match scope env ?on_end [packed program; packed other] steps run with
    | Ok (result, runs) -> result :: List.map Fake.name runs | Error error -> [error] in
  strings "the result and the runs in their order" [String.concat "; " [good_run; good_run; good_run]; "tool"; "other"; "tool"]
    (within [ok other; ok program; ok program] (fun runner ->
      let one = shown runner program in let two = shown runner other in
      String.concat "; " [one; two; shown runner program]));
  strings "steps behind those of another program" ["0 \"a\" \"\"; 0 \"b\" \"\"; 0 \"c\" \"\""; "other"; "tool"; "tool"]
    (let step stdout = Fake.finish ~stdout ~status:0 in
     within [step "b" program; step "c" program; step "a" other] (fun runner ->
       let a = shown runner other in let b = shown runner program in String.concat "; " [a; b; shown runner program]));
  strings "each step left" ["left: tool other tool"]
    (within [ok program; ok program; ok other; ok program] (fun runner -> shown runner program));
  strings "the first of two unexpected runs" ["unexpected: other"]
    (within [] (fun runner -> ignore (shown runner other); shown runner program));
  strings "an unexpected run before the steps left" ["unexpected: other"] (within [ok program] (fun runner ->
    text "it gets" "guard_broken" (shown runner other); shown runner other));
  strings "a refused run takes no step" ["left: tool"]
    (within [ok program] (fun runner -> shown ~input:(String.make 200_001 'i') runner program));
  strings "steps of a program that is disabled" ["program_disabled:changed"; "left: tool"]
    (one env ~disabled:[packed program, Er.Changed] program [ok]);
  (* What [run] raises leaves as it is, whatever else could be said, the runner is
     closed, and the files are gone. *)
  let before = open_descriptors () in
  let kept = ref None in
  let keep runner = number "files" 1 (List.length (listed temporary)); kept := Some runner in
  let closed name =
    text (name ^ ": closed") "program_disabled:guard_refused" (shown (Option.get !kept) program);
    strings (name ^ ": files") [] (listed temporary);
    number (name ^ ": descriptors") before (open_descriptors ()) in
  let mine = Mine "own" in
  (match within [ok program] (fun runner -> keep runner; ignore (shown runner other); raise mine) with
   | _ -> Alcotest.fail "it returned" | exception raised -> Alcotest.(check bool) "the same exception" true (raised == mine));
  closed "an exception";
  text "a cancellation" "cancelled"
    (Fiber.first (fun () -> String.concat " " (within [] (fun runner -> keep runner; Fiber.await_cancel ())))
       (fun () -> Fiber.yield (); "cancelled"));
  closed "a cancellation";
  text "a cancellation in a silent run" "cancelled"
    (Fiber.first (fun () -> String.concat " " (within [silent program] (fun runner -> keep runner; shown runner program)))
       (fun () -> for _ = 1 to 10 do Fiber.yield () done; "cancelled"));
  closed "a cancellation in a silent run";
  Alcotest.check_raises "a cancelled switch" mine (fun () ->
    ignore (Eio.Switch.run (fun sw ->
      Fiber.fork ~sw (fun () -> Fiber.yield (); raise mine);
      within [] (fun runner -> keep runner; Fiber.await_cancel ())) : string list));
  closed "a cancelled switch";
  strings "a return" [""] (within [] (fun runner -> keep runner; ""));
  closed "a return";
  (* Two scopes at once share nothing. *)
  let inner, outer = good (scope env [packed program] [ok program] (fun outer ->
    let inner = within [Fake.finish ~stdout:"inner" ~status:0 program] (fun inner -> shown inner program) in
    inner, shown outer program)) |> fst in
  strings "a scope inside another" ["0 \"inner\" \"\""; "tool"; good_run] (inner @ [outer])

let test_on_end env =
  let program = tool () and other = declare ~effect_kind:P.Program.Effectful "other" P.Args.empty in
  let told = ref [] in
  let observed ?(on_end = fun e -> told := ended e :: !told) steps run =
    told := [];
    let failures, _ = good (scope env ~on_end [packed program; packed other] steps (fun runner ->
      run runner; P.observer_failures runner)) in
    List.rev !told @ [string_of_int failures] in
  strings "each run that started" ["tool ok"; "other outcome_unknown"; "tool start_failed"; "other cleanup_unconfirmed unconfirmed"; "0"]
    (observed [ok program; silent other; Fake.fail Fake.Guard_breaks_before_start program; Fake.fail Fake.Start_fails program;
               Fake.fail Fake.Guard_breaks_after_start other] (fun runner ->
       List.iter (fun run -> ignore (run runner : string))
         [(fun r -> shown r program); (fun r -> shown r other); (fun r -> shown r program); (fun r -> shown r program);
          (fun r -> shown r other); (fun r -> shown r other)]));
  let gives_up steps asked = observed steps (fun runner ->
    Fiber.first (fun () -> ignore (shown runner asked : string)) (fun () ->
      (* The step takes its frame and is silent well before this. *)
      for _ = 1 to 12 do Fiber.yield () done)) in
  Alcotest.(check bool) "a caller that gives up" true
    (List.mem (gives_up [silent program] program) [["tool cancelled"; "0"]; ["tool timeout:idle"; "0"]]);
  (* An exception from it changes nothing and is counted, as in production. *)
  strings "it raises" ["2"] (observed ~on_end:(fun _ -> raise (Mine "observer")) [ok program; ok program] (fun runner ->
    text "the first" good_run (shown runner program); text "the second" good_run (shown runner program)))

(* A run in a fiber that outlives the scope, and a caller that gives up, at every
   moment of a silent run: the cleanup is confirmed each time. *)
let test_moments env =
  let outlives effect_kind expected =
    let program = tool ~effect_kind () in
    let before = open_descriptors () in
    let ends = List.init 150 (fun n ->
      Eio.Switch.run @@ fun sw ->
      match scope env [packed program] [silent program] (fun runner ->
          let result = Fiber.fork_promise ~sw (fun () -> shown runner program) in
          if n = 149 then ignore (Eio.Promise.await result) else for _ = 1 to n do Fiber.yield () done;
          runner, result) with
      | Ok ((runner, result), _) ->
          number "runs after the scope" 0 (I.Runner.running runner); Some (Eio.Promise.await_exn result)
      | Error "left: tool" -> None
      | Error error -> Alcotest.fail error) in
    strings "outlives" expected (List.sort_uniq compare (List.filter_map Fun.id ends));
    number "descriptors" before (open_descriptors ()) in
  outlives P.Program.Read_only ["outcome_unknown"; "program_disabled:guard_refused"; "timeout:idle"];
  outlives P.Program.Effectful ["outcome_unknown"; "program_disabled:guard_refused"];
  let gives_up ?required step ends =
    let program = tool () in
    let before = open_descriptors () in
    let seen = List.init 150 (fun n ->
      let told = ref [] in
      let on_end e = told := ended e :: !told in
      let run runner =
        ignore (Fiber.first (fun () -> shown runner program) (fun () -> for _ = 1 to n do Fiber.yield () done; "gave up") : string);
        text "then a good run, or none is left" "" (match shown runner program with
          | "0 \"ok\" \"\"" | "timeout:idle" | "guard_broken" | "timeout:total" -> "" | other -> other) in
      match scope env ~on_end [packed program] [step program; ok program] run with
      | Ok _ | Error "left: tool" | Error "unexpected: tool" -> String.concat ", " (List.rev !told)
      | Error error -> Alcotest.fail error) in
    strings "no other end" [] (List.filter (fun told -> not (List.mem told ends)) seen);
    Option.iter (fun ended -> Alcotest.(check bool) (ended ^ ": seen") true (List.mem ended seen)) required;
    number "descriptors" before (open_descriptors ()) in
  gives_up silent ~required:"tool cancelled, tool ok" ["tool timeout:idle"; "tool cancelled, tool ok"; "tool ok"; "tool timeout:idle, tool ok"];
  gives_up ok ["tool ok"; "tool ok, tool ok"; "tool cancelled, tool ok"];
  gives_up (Fake.fail Fake.Drips) ["tool timeout:total"; "tool timeout:total, tool ok"; "tool cancelled, tool ok"; "tool ok"]

(* A run whose cleanup is not confirmed keeps its slot, so the next scope would
   miss it if the counter were that of the process. *)
let test_slots env =
  let program = tool ~max_concurrent:1 () in
  let held = I.Runner.process_slots_held () in
  let within steps = fst (good (scope env ~max_concurrent:1 [packed program] (List.map (fun step -> step program) steps)
    (fun runner -> let result = shown runner program in
      number "during it" held (I.Runner.process_slots_held ()); result))) in
  for _ = 1 to 20 do text "unconfirmed" "cleanup_unconfirmed" (within [Fake.fail Fake.Guard_breaks_after_start]) done;
  text "then a good run" good_run (within [ok]);
  number "the counter of the process" held (I.Runner.process_slots_held ())

(* The engine's second look, when the guard is ready, refuses a program that has
   been disabled since the first. That is no fault of the double. *)
let test_beside env =
  let program = tool () in
  (* The second fiber runs when the first waits for the ready byte. *)
  let result, runs = good (scope env [packed program] [ok program] (fun runner ->
    fst (Fiber.pair (fun () -> shown runner program) (fun () ->
      I.Installation.disable (I.Runner.installation runner) "tool" Er.Cleanup_unconfirmed)))) in
  text "disabled meanwhile" "program_disabled:cleanup_unconfirmed" result;
  number "it was started" 1 (List.length runs);
  (* And by a run beside it, at each moment of that one. *)
  let ends = List.init 100 (fun n ->
    match scope env [packed program] [Fake.fail Fake.Guard_breaks_after_start program; ok program]
        (fun runner -> Fiber.pair (fun () -> shown runner program) (fun () ->
          for _ = 1 to n do Fiber.yield () done; shown runner program)) with
    | Ok ((first, second), _) -> text "the first" "cleanup_unconfirmed" first; second
    | Error "left: tool" -> "not started"
    | Error error -> Alcotest.fail error) in
  strings "no other end" []
    (List.filter (fun result -> not (List.mem result [good_run; "not started"; "program_disabled:cleanup_unconfirmed"])) ends);
  Alcotest.(check bool) "refused at the second look" true (List.mem "program_disabled:cleanup_unconfirmed" ends)

(* {2 The clock} *)

let test_clock env =
  let large = String.make 200_000 'i' in
  let cases () =
    let check name expected ?input program step = name, [expected; "tool " ^ expected; "tool"], fun () -> one env ?input program [step] in
    [ check "idle below total" "timeout:idle" (tool ()) silent;
      check "idle equal to total" "timeout:total" (tool ~total:30_000 ()) silent;
      check "total below idle" "timeout:total" (tool ~total:20_000 ()) silent;
      check "a large input" "timeout:idle" ~input:large (tool ()) silent;
      check "a large input, equal" "timeout:total" ~input:large (tool ~total:30_000 ()) silent;
      check "much output" "timeout:idle" (tool ()) (Fake.fail (Fake.Silent_after (String.make 70_000 'o')));
      check "the longest limits" "timeout:idle" (tool ~idle:599_999 ~total:600_000 ()) silent;
      check "drips" "timeout:total" ~input:large (tool ()) (Fake.fail Fake.Drips) ] in
  List.iter (fun (name, expected, run) -> each name expected run) (cases ());
  (* All of it once more, in less than a second. A loaded machine gets three tries. *)
  let timed () =
    let start = Unix.gettimeofday () in
    List.iter (fun (_, _, run) -> ignore (run () : string list)) (cases ());
    Unix.gettimeofday () -. start in
  Alcotest.(check bool) "under a second" true (List.exists (fun () -> timed () < 1.) [(); (); ()])

(* {2 At the same time} *)

let test_fibers env =
  let program = tool () and other = declare "other" P.Args.empty in
  each "a silent run among others" [good_run; good_run; good_run; "timeout:idle"; "4"] (fun () ->
    let results, runs = good (scope env [packed program] [ok program; silent program; ok program; ok program] (fun runner ->
      Fiber.List.map (fun () -> shown runner program) [(); (); (); ()])) in
    List.sort compare results @ [string_of_int (List.length runs)]);
  each "different programs take their own" ["0 \"one\" \"\""; "0 \"two\" \"\""] (fun () ->
    let finish stdout program = Fake.finish ~stdout ~status:0 program in
    fst (good (scope env [packed program; packed other] [finish "two" other; finish "one" program]
      (fun runner -> Fiber.List.map (shown runner) [program; other]))))

let test_domains env =
  let program = tool () in
  let abroad work = Eio.Domain_manager.run (Eio.Stdenv.domain_mgr env) work in
  (* One runner in three domains: every step is taken once. *)
  each "one runner" ([good_run; good_run; good_run; good_run; "timeout:idle"; "timeout:idle"] @ ["6"]) (fun () ->
    let results, runs = good (scope env [packed program]
      [ok program; silent program; ok program; silent program; ok program; ok program] (fun runner ->
        let two () = let first = shown runner program in [first; shown runner program] in
        List.concat (Fiber.List.map (fun work -> work ()) [two; (fun () -> abroad two); (fun () -> abroad two)]))) in
    List.sort compare results @ [string_of_int (List.length runs)]);
  (* The end of the scope stops and waits for a run in another domain, at each moment
     of that run. The other domain ends the scope, and is held until it sees that the
     runner is closed, so the moment does not depend on how fast each domain is. A
     program that is disabled answers at once, whether the runner is open or not. *)
  let off = declare "off" P.Args.empty in
  let results = List.init times (fun n ->
    Eio.Switch.run @@ fun sw ->
    let begun, begin_ = Eio.Promise.create () in
    let result, runs = good (scope env ~disabled:[packed off, Er.Changed] [packed program; packed off] [silent program] (fun runner ->
      let result = Fiber.fork_promise ~sw (fun () -> abroad (fun () ->
        fst (Fiber.pair (fun () -> shown runner program) (fun () ->
          for _ = 1 to n do Fiber.yield () done;
          Eio.Promise.resolve begin_ ();
          while shown runner off = "program_disabled:changed" do Domain.cpu_relax () done)))) in
      Eio.Promise.await begun; result)) in
    number "it was started" 1 (List.length runs);
    Eio.Promise.await_exn result) in
  strings "no other end" []
    (List.filter (fun result -> not (List.mem result ["outcome_unknown"; "timeout:idle"; "program_disabled:guard_refused"])) results);
  Alcotest.(check bool) "stopped" true (List.mem "outcome_unknown" results);
  let run step = abroad (fun () -> List.init times (fun _ -> List.hd (one env program [step]))) in
  Alcotest.(check bool) "scopes in three domains" true
    (Fiber.List.map run [ok; silent; Fake.fail Fake.Drips]
     = List.map (fun result -> List.init times (fun _ -> result)) [good_run; "timeout:idle"; "timeout:total"])

(* {2 The environment} *)

let test_environment env =
  with_temporary @@ fun temporary ->
  let program = tool () and read = "FRAMEWORK_ENV" in
  Fun.protect ~finally:(fun () -> Unix.putenv read "test") @@ fun () ->
  let tried steps =
    let called = ref false in
    let result = match scope env [packed program] steps (fun _ -> called := true) with Ok _ -> "ok" | Error error -> error in
    result ^ if !called then ", called" else "" in
  List.iter (fun value ->
    (match value with None -> Unix.unsetenv read | Some value -> Unix.putenv read value);
    let name = Option.value value ~default:"(unset)" in
    text name "not a test environment" (tried []);
    text (name ^ ", with a bad script") "not a test environment" (tried [Fake.finish ~status:256 program]))
    [None; Some "production"; Some "development"; Some "TEST"; Some "test "; Some ""; Some "testing"];
  strings "no files" [] (listed temporary);
  Unix.putenv read "test";
  text "test" "ok, called" (tried []);
  let result, _ = good (scope env [packed program] [ok program] (fun runner -> Unix.putenv read "production"; shown runner program)) in
  text "read once" good_run result

(* {2 The files} *)

let test_files env =
  let program = tool () and other = declare "other" P.Args.empty in
  let programs = [packed program; packed other] in
  let kind file =
    let st = Unix.lstat file in
    match st.st_kind with
    | Unix.S_LNK -> "link"
    | S_DIR -> Printf.sprintf "directory %o" st.st_perm
    | _ -> Printf.sprintf "file %o %d" st.st_perm st.st_size in
  (* The only directory that the double made. *)
  let made temporary = Filename.concat temporary (List.hd (listed temporary)) in
  let inside directory = List.map (fun file -> file ^ " " ^ kind (Filename.concat directory file)) (listed directory) in
  let mask = Unix.umask 0o077 in
  Fun.protect ~finally:(fun () -> ignore (Unix.umask mask : int)) @@ fun () ->
  List.iter (fun mask ->
    ignore (Unix.umask 0o022 : int);
    with_temporary @@ fun temporary ->
    ignore (Unix.umask mask : int);
    let (), _ = good (scope env ~disabled:[packed other, Er.Changed] programs [ok program] (fun runner ->
      text "the directory" "directory 700" (kind (made temporary));
      strings "what is in it" [".guard file 500 0"; ".work directory 500"; "tool file 400 0"] (inside (made temporary));
      text "a run" good_run (shown runner program))) in
    strings "gone" [] (listed temporary)) [0o022; 0o000; 0o277];
  ignore (Unix.umask 0o022 : int);
  (* What is not as the double made it stays, and is a fault. [after]: what is left
     of the directory. The first fault is raised, before anything is said of a step
     that is left: one of the system's where the change is only an addition or a
     removal, and otherwise the double's own. *)
  let changed name ?(by = "the double") ?(raises = false) change after =
    with_temporary @@ fun temporary ->
    let before = open_descriptors () in
    let where = ref "" in
    let ended = match scope env programs [ok program; ok program] (fun runner ->
        text name good_run (shown runner program);
        where := made temporary;
        (* More than one step of a file system's clock: Linux gives the number of a
           removed file to the next one at once, and then only the times differ. *)
        Unix.sleepf 0.02;
        change ~temporary ~directory:!where;
        if raises then raise (Mine "own")) with
      | Ok _ -> "ok" | Error error -> error
      | exception Mine _ -> "mine" | exception Failure _ -> "the double" | exception Unix.Unix_error _ -> "the system" in
    text (name ^ ": the end") (if raises then "mine" else by) ended;
    strings (name ^ ": left") after (try inside !where with Sys_error _ -> ["nothing"]);
    number (name ^ ": descriptors") before (open_descriptors ()) in
  let file directory name = Filename.concat directory name in
  let write path text = Out_channel.with_open_bin path (fun out -> output_string out text) in
  let extra ~temporary:_ ~directory = write (file directory "extra") "mine" in
  changed "a file more" ~by:"the system" extra ["extra file 644 4"];
  changed "a file more, and an exception" ~raises:true extra ["extra file 644 4"];
  changed "a file that is replaced" (fun ~temporary:_ ~directory ->
    Unix.unlink (file directory "tool"); write (file directory "tool") "mine") ["tool file 644 4"];
  changed "an empty one in its place" (fun ~temporary:_ ~directory ->
    Unix.unlink (file directory ".guard"); write (file directory ".guard") "") [".guard file 644 0"];
  changed "a file that is written" (fun ~temporary:_ ~directory ->
    Unix.chmod (file directory "tool") 0o600; write (file directory "tool") "mine") ["tool file 600 4"];
  changed "a file with a second name" (fun ~temporary ~directory ->
    Unix.link (file directory "tool") (file temporary "target")) ["tool file 400 0"];
  changed "a file that is gone" ~by:"the system" (fun ~temporary:_ ~directory -> Unix.unlink (file directory "tool")) ["nothing"];
  changed "a new working directory" (fun ~temporary:_ ~directory ->
    Unix.rmdir (file directory ".work"); Unix.mkdir (file directory ".work") 0o500) [".work directory 500"];
  changed "a working directory that was used" (fun ~temporary:_ ~directory ->
    let work = file directory ".work" in
    Unix.chmod work 0o700; write (Filename.concat work "gone") "mine"; Unix.unlink (Filename.concat work "gone");
    Unix.chmod work 0o500) [".work directory 500"];
  changed "a file in the working directory" (fun ~temporary:_ ~directory ->
    Unix.chmod (file directory ".work") 0o700; write (file directory ".work/kept") "mine") [".work directory 700"];
  changed "another empty working directory" (fun ~temporary ~directory ->
    Unix.mkdir (file temporary "target") 0o700; Unix.rmdir (file directory ".work");
    Unix.rename (file temporary "target") (file directory ".work")) [".work directory 700"];
  changed "a link to a file" (fun ~temporary ~directory ->
    write (file temporary "target") "mine"; Unix.unlink (file directory "tool");
    Unix.symlink (file temporary "target") (file directory "tool")) ["tool link"];
  changed "a link in place of the working directory" (fun ~temporary:_ ~directory ->
    Unix.rmdir (file directory ".work"); Unix.symlink "/nonexistent" (file directory ".work")) [".work link"];
  changed "a link to a directory" (fun ~temporary ~directory ->
    Unix.mkdir (file temporary "target") 0o700; Unix.rmdir (file directory ".work");
    Unix.symlink (file temporary "target") (file directory ".work")) [".work link"];
  (* The double's own directory. What takes its place is made after the removal, so on
     Linux it can have the same number. *)
  let all = [".guard file 500 0"; ".work directory 500"; "other file 400 0"; "tool file 400 0"] in
  changed "another mode" (fun ~temporary:_ ~directory -> Unix.chmod directory 0o750) all;
  let emptied directory =
    List.iter (fun name -> Unix.unlink (file directory name)) [".guard"; "other"; "tool"];
    Unix.rmdir (file directory ".work"); Unix.rmdir directory in
  let kept = ref "" in
  let replaced name change expected =
    with_temporary @@ fun temporary ->
    let ended = match scope env programs [] (fun _ -> kept := made temporary; emptied !kept; change temporary !kept) with
      | _ -> "returned" | exception Failure _ -> "the double" | exception Unix.Unix_error _ -> "the system" in
    text (name ^ ": the end") "the double" ended;
    text (name ^ ": left") expected (kind !kept) in
  replaced "a new directory" (fun _ directory -> Unix.mkdir directory 0o755) "directory 755";
  replaced "a link" (fun temporary directory ->
    Unix.mkdir (file temporary "target") 0o700; Unix.symlink (file temporary "target") directory) "link";
  (* An empty directory is the double's only if something in it still was. Nothing
     else tells its own, emptied, from another one with the same number and mode,
     which Linux can give to the second here. *)
  let emptied_then name change =
    with_temporary @@ fun temporary ->
    (match scope env programs [] (fun _ -> kept := made temporary; change !kept) with
     | _ -> Alcotest.fail (name ^ ": returned") | exception (Failure _ | Unix.Unix_error _) -> ());
    text (name ^ ": left") "directory 700" (try kind !kept with Unix.Unix_error _ -> "nothing") in
  emptied_then "its own directory without its files" (fun directory ->
    List.iter (fun name -> Unix.unlink (file directory name)) [".guard"; "other"; "tool"];
    Unix.rmdir (file directory ".work"));
  emptied_then "a new directory with its mode" (fun directory -> emptied directory; Unix.mkdir directory 0o700);
  (* Another directory in place of the double's, behind a link and not. *)
  with_temporary @@ fun temporary ->
  let moved = file temporary "moved" and ended = ref [] in
  List.iter (fun link ->
    let where = ref "" in
    (match scope env programs [] (fun _ ->
       where := made temporary;
       Unix.rename !where moved;
       if link then Unix.symlink moved !where else Unix.mkdir !where 0o700) with
     | _ -> ended := "returned" :: !ended | exception (Failure _ | Unix.Unix_error _) -> ended := "raised" :: !ended);
    strings "all of it is there" all (inside moved);
    if not link then text "and the other" "directory 700" (kind !where);
    ignore (Sys.command (Filename.quote_command "rm" ["-rf"; !where; moved]) : int)) [true; false];
  strings "both" ["raised"; "raised"] !ended

(* The files cannot be made: the callback is not called. *)
let test_not_made env =
  with_temporary @@ fun temporary ->
  let program = tool () in
  let tried () =
    let called = ref false in
    let ended = match scope env [packed program] [] (fun _ -> called := true) with
      | Ok _ -> "ok" | Error error -> error | exception (Sys_error _ | Unix.Unix_error _ | Failure _) -> "raised" in
    ended ^ if !called then ", called" else "" in
  Filename.set_temp_dir_name (Filename.concat temporary "missing");
  text "no directory" "raised" (tried ());
  Filename.set_temp_dir_name temporary;
  text "then one" "ok, called" (tried ());
  (* A umask changes nothing: every mode is set again. *)
  let mask = Unix.umask 0o777 in
  let ended = Fun.protect ~finally:(fun () -> ignore (Unix.umask mask : int)) tried in
  text "the strictest umask" "ok, called" ended;
  strings "nothing left" [] (listed temporary)

(* {2 Records} *)

let test_records env =
  let args = P.Args.(option "--width" (int ~min:1 ~max:4096) @@ flag "--strip" @@ terminator
                     @@ positional (text Line ~max_bytes:20) empty) in
  let described run = Printf.sprintf "%s [%s] %S" (Fake.name run) (String.concat "; " (Fake.arguments run)) (Fake.input run) in
  let runs declared = snd (good (scope env [packed declared] [ok declared; Fake.fail Fake.Guard_breaks_before_start declared]
    (fun runner ->
      text "a run" good_run (show (P.run runner P.Scope.ambient (P.invoke ~stdin:"in\000put" declared 640 true "a b")));
      ignore (P.run runner P.Scope.ambient (P.invoke declared 1 false "c"))))) in
  let expected = ["typed [--width=640; --strip; --; a b] \"in\\000put\""; "typed [--width=1; --; c] \"\""] in
  strings "each run" expected (List.map described (runs (declare "typed" args)));
  strings "with a first word" expected (List.map described (runs (declare ~argv0:"other-name" "typed" args)))

(* What a structural dump sees: objects are opaque to it, as in
   test/fake_redaction. *)
let rec dump value =
  if Obj.is_int value then ""
  else if Obj.tag value = Obj.string_tag then Obj.obj value ^ "\n"
  else if Obj.tag value < Obj.lazy_tag then String.concat "" (List.init (Obj.size value) (fun i -> dump (Obj.field value i)))
  else ""

let test_redaction env =
  let argument = "S3ntinelArgument" and input = "S3ntinelInput" in
  let program = declare "typed" P.Args.(positional (text Word ~max_bytes:20) empty) in
  let programs = registry [packed program] in
  let printed = Buffer.create 100 in
  let note name value = Buffer.add_string printed (name ^ dump (Obj.repr value)) in
  let send runner = P.run runner P.Scope.ambient (P.invoke ~stdin:input program argument) in
  let on_end e = note "on_end" e in
  let results, runs = good (scope env ~on_end [packed program]
    [ok program; silent program; Fake.finish ~status:1 program; Fake.fail Fake.Guard_breaks_after_start program]
    (fun runner -> List.init 4 (fun _ -> send runner))) in
  note "results" results; note "runs" runs;
  List.iter (fun run -> Buffer.add_string printed (Format.asprintf "%a\n" Fake.pp_run run)) runs;
  note "unexpected" (Fake.with_runner env programs [] send);
  note "left" (Fake.with_runner env programs [ok program; ok program] send);
  note "invalid" (Fake.with_runner env programs [Fake.finish ~status:256 program] send);
  (match Fake.with_runner env programs [ok program] (fun runner -> ignore (send runner); raise (Mine "raised")) with
   | _ -> Alcotest.fail "it returned" | exception raised -> Buffer.add_string printed (Printexc.to_string raised));
  let printed = Buffer.contents printed in
  List.iter (fun word -> Alcotest.(check bool) ("control: " ^ word) true (contains printed word)) ["typed"; "raised"; "ok"];
  List.iter (fun word -> Alcotest.(check bool) (word ^ " is not printed") false (contains printed word)) [argument; input];
  let run = List.hd runs in
  text "the printer" "typed, 1 arguments of 16 bytes, input 13 bytes" (Format.asprintf "%a" Fake.pp_run run);
  (* Control: the record has them. *)
  strings "the accessors" [argument; input] (Fake.arguments run @ [Fake.input run])

(* {2 A fault of the double itself}

   It has no descriptor left: for its files, for the start of a guard, or for a
   silent step, which looks around with one. The engine takes both of the last for
   a broken guard or an unconfirmed cleanup. In a process of its own, with few
   descriptors. *)
let few case =
  let bound = Bound.start 20. in
  Bound.run bound "few descriptors" @@ fun () -> Eio_main.run @@ fun env ->
  with_temporary @@ fun temporary ->
  let program = tool () and other = declare "other" P.Args.empty in
  let taken = ref [] in
  let rec take () = match Unix.openfile "/dev/null" [Unix.O_RDONLY] 0 with
    | fd -> taken := fd :: !taken; take () | exception Unix.Unix_error (Unix.EMFILE, _, _) -> () in
  let rec give n = match !taken with
    | fd :: rest when n > 0 -> Unix.close fd; taken := rest; give (n - 1) | _ -> () in
  let run ?(before = ignore) steps work =
    let seen = ref "not called" and descriptors = open_descriptors () in
    before ();
    let ended = match scope (env :> Eio_unix.Stdenv.base) [packed program; packed other] steps (fun runner -> seen := work runner) with
      | Ok _ -> "ok" | Error error -> error
      | exception (Unix.Unix_error (Unix.EMFILE, _, _) | Failure _ | Sys_error _) -> "raised"
      | exception Mine _ -> "mine" in
    give max_int;
    print_endline (Printf.sprintf "%s, %s, %d left" !seen ended
      (List.length (listed temporary) + abs (open_descriptors () - descriptors))) in
  match case with
  | "files" -> for free = 0 to 5 do run ~before:(fun () -> take (); give free) [] (fun _ -> "called") done
  | "start" ->
      for free = 0 to 24 do run [ok program] (fun runner -> take (); give free; shown runner program) done
  | "hidden" -> run [ok program] (fun runner -> take (); give 12; ignore (shown runner program : string); raise (Mine "own"))
  | _ ->
      (* The last descriptor goes at each moment of a run. *)
      for moment = 0 to 100 do
        run [silent program] (fun runner ->
          fst (Fiber.pair (fun () -> shown runner program)
                 (fun () -> for _ = 1 to moment do Fiber.yield () done; take ())))
      done

let test_own_fault _env =
  let said case =
    let listed = Unix.open_process_args_in "/bin/sh"
        [| "sh"; "-c"; "ulimit -n 60 && exec \"$0\" few \"$1\""; Sys.executable_name; case |] in
    let lines = In_channel.input_lines listed in
    Alcotest.(check bool) (case ^ ": it ended") true (Unix.close_process_in listed = Unix.WEXITED 0);
    lines in
  let distinct = List.fold_left (fun ends line -> if List.mem line ends then ends else ends @ [line]) [] in
  strings "its files" ["not called, raised, 0 left"; "called, ok, 0 left"] (distinct (said "files"));
  (* With too few for the engine's own the run fails as a real one does, and no
     step is taken. *)
  let engine = "guard_broken, left: tool, 0 left" and double = "guard_broken, raised, 0 left"
  and answered = good_run ^ ", ok, 0 left" in
  let start = said "start" in
  strings "the start of a guard" [engine; double; answered] (distinct start);
  text "enough, as the interface says" answered (List.nth start 17);
  text "and no less" double (List.nth start 16);
  strings "hidden by the callback's own" ["not called, mine, 0 left"] (said "hidden");
  let ends = List.sort_uniq compare (said "step") in
  let step = "cleanup_unconfirmed, raised, 0 left" in
  Alcotest.(check bool) "a step" true (List.mem step ends);
  (* The last descriptor goes when the guard has been started and is not ready. So
     the engine cannot look at its files once more. *)
  text "the second look" double (List.hd (said "step"));
  strings "no other end" [] (List.filter (fun line -> not (List.mem line [engine; double; step; "timeout:idle, ok, 0 left"])) ends)

let tests () =
  Unix.putenv "FRAMEWORK_ENV" "test";
  let bound = Bound.start 60. in
  let test name run = Alcotest.test_case name `Quick (fun () ->
    Bound.run bound name (fun () -> Eio_main.run (fun env -> run (env :> Eio_unix.Stdenv.base)))) in
  Alcotest.run "process double"
  ["steps", [test "each step" test_steps; test "statuses and outputs" test_finish; test "the guard's words" test_words;
             test "every error" test_errors];
   "scope", [test "invalid scripts" test_invalid; test "the rules" test_scope; test "the observer" test_on_end;
             test "every moment" test_moments; test "slots" test_slots;
             test "disabled by a run beside it" test_beside; test "the environment" test_environment;
             test "the files" test_files; test "files that cannot be made" test_not_made; test "a fault of its own" test_own_fault];
   "clock", [test "limits" test_clock];
   "at once", [test "fibers" test_fibers; test "domains" test_domains];
   "records", [test "what was asked" test_records; test "nothing private" test_redaction]]

let () = match Sys.argv with
  | [| _; "few"; case |] -> Unix.putenv "FRAMEWORK_ENV" "test"; few case
  | _ -> tests ()
