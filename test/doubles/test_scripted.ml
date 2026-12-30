(* outbound-03 Task 2: the clock that stands still and the process manager that
   starts nothing, by themselves. *)
module Clock = Framework_scripted.Clock
module Process = Framework_scripted.Process
module Fiber = Eio.Fiber
module Promise = Eio.Promise
module Mono = Eio.Time.Mono

type limit = Idle | Total | Resolve

let bound = Bound.start 60.
let test name run = Alcotest.test_case name `Quick (fun () -> Bound.run bound name (fun () -> Eio_main.run run))

let since start clock = Mtime.Span.to_float_ns (Mtime.span start (Clock.now clock)) /. 1e9
let label = function None -> "-" | Some Idle -> "idle" | Some Total -> "total" | Some Resolve -> "resolve"
let names clock = List.map (fun (limit, _) -> label limit) (Clock.waits clock)
let strings = Alcotest.(check (list string))
let seconds = Alcotest.(check (float 0.))
let passed = Alcotest.testable (fun out result ->
  Format.pp_print_string out (match result with `Passed -> "passed" | `Within -> "within")) ( = )

(* Until the fibers that can run have run. *)
let settle () = for _ = 1 to 50 do Fiber.yield () done

(* {2 The clock} *)

let test_still env =
  let clock : limit Clock.t = Clock.create () in
  let start = Clock.now clock in
  let ended = ref false in
  let result = Eio.Time.with_timeout (Eio.Stdenv.clock env) 0.05 (fun () ->
    Mono.sleep (Clock.mono clock) 0.001; ended := true; Ok ()) in
  Alcotest.(check bool) "a wait of 1 ms goes on" true (result = Error `Timeout && not !ended);
  seconds "and the clock stands" 0. (since start clock);
  Alcotest.(check bool) "also as Eio sees it" true (Mtime.equal start (Mono.now (Clock.mono clock)));
  Mono.sleep_until (Clock.mono clock) start;
  strings "a wait for a moment that has passed ends" [] (names clock)

(* By due time, and those of one moment in the order in which they began. *)
let test_order _env =
  let clock = Clock.create () in
  let start = Clock.now clock and woken = ref [] in
  Eio.Switch.run @@ fun sw ->
  let wait ?limit name length = Fiber.fork ~sw (fun () ->
    Mono.sleep (Clock.mono ?limit clock) length;
    woken := Printf.sprintf "%s at %g" name (since start clock) :: !woken) in
  wait "c" 3.; wait ~limit:Total "b1" 2.; wait "a" 1.; wait ~limit:Idle "b2" 2.; wait "d" 4.; wait ~limit:Resolve "b3" 2.;
  strings "the waits" ["-"; "total"; "idle"; "resolve"; "-"; "-"] (names clock);
  Alcotest.(check (list (float 0.))) "when they are due" [1.; 2.; 2.; 2.; 3.; 4.]
    (List.map (fun (_, due) -> Mtime.Span.to_float_ns (Mtime.span start due) /. 1e9) (Clock.waits clock));
  Clock.advance clock 0.5;
  strings "nothing due" [] !woken;
  Clock.advance clock 2.5;
  strings "all that is due, the end included" ["a at 3"; "b1 at 3"; "b2 at 3"; "b3 at 3"; "c at 3"] (List.rev !woken);
  strings "the rest waits" ["-"] (names clock);
  Clock.advance clock 1.;
  Alcotest.(check string) "to its end" "d at 4" (List.hd !woken)

let test_cancelled _env =
  let clock = Clock.create () in
  let woken = ref [] in
  Eio.Switch.run @@ fun sw ->
  let wait name length = Mono.sleep (Clock.mono ~limit:Idle clock) length; woken := name :: !woken in
  Fiber.fork ~sw (fun () -> wait "other" 1.);
  Fiber.first (fun () -> wait "cancelled" 1.) (fun () ->
    Alcotest.(check int) "both wait" 2 (List.length (Clock.waits clock)));
  Alcotest.(check int) "one has gone" 1 (List.length (Clock.waits clock));
  Clock.advance clock 1.;
  strings "and is not woken" ["other"] !woken;
  strings "nothing is left" [] (names clock)

let test_no_waiter _env =
  let clock : limit Clock.t = Clock.create () in
  let start = Clock.now clock in
  Clock.advance clock 5.;
  Clock.advance clock 0.;
  seconds "moved" 5. (since start clock);
  Eio.Switch.run @@ fun sw ->
  let ended = ref false in
  Fiber.fork ~sw (fun () -> Mono.sleep (Clock.mono clock) 1.; ended := true);
  Clock.advance clock 0.999;
  Alcotest.(check bool) "a later wait counts from there" false !ended;
  Clock.advance clock 0.001;
  Alcotest.(check bool) "to its due time" true !ended

(* A length that ends at a limit or after it: the limit comes first. *)
let test_limit_first _env =
  let result ~total lengths =
    let clock = Clock.create () in
    let limit = Eio.Time.Timeout.seconds (Clock.mono ~limit:Total clock) total in
    Eio.Time.Timeout.run limit (fun () -> List.iter (Clock.advance clock) lengths; Ok ()) = Error `Timeout in
  let check name expected total lengths = Alcotest.(check bool) name expected (result ~total lengths) in
  check "before" false 3. [1.; 1.];
  check "equal" true 2. [1.; 1.];
  check "after" true 1.5 [1.; 1.];
  (* Eio rounds some lengths down, so that twice one of them is not the double. *)
  let span ms = Int64.of_float (float_of_int ms /. 1000. *. 1e9) in
  let odd = List.filter (fun ms -> Int64.compare (Int64.mul 2L (span ms)) (span (2 * ms)) < 0) (List.init 60_000 succ) in
  Alcotest.(check bool) "there are such lengths" true (odd <> []);
  let of_ms ms = float_of_int ms /. 1000. in
  List.iter (fun ms ->
    check (Printf.sprintf "twice %d ms" ms) true (of_ms (2 * ms)) [of_ms ms; of_ms ms];
    check (Printf.sprintf "twice %d ms, 1 ms before" ms) false (of_ms (2 * ms + 1)) [of_ms ms; of_ms ms]) odd

(* The named wait and no other, whatever else is due before it. *)
let test_choice _env =
  let after waits ~within limit =
    let clock = Clock.create () in
    let start = Clock.now clock in
    Eio.Switch.run @@ fun sw ->
    List.iter (fun (limit, length) ->
      Fiber.fork_daemon ~sw (fun () -> Mono.sleep (Clock.mono ?limit clock) length; Fiber.await_cancel ())) waits;
    let result = Clock.pass clock ~within limit in
    result, since start clock in
  let check name expected waits limit =
    Alcotest.(check (pair passed (float 0.))) name expected (after waits ~within:Total limit) in
  let others = [None, 1.; Some Total, 9.; Some Resolve, 2.; Some Idle, 5.; None, 7.] in
  check "idle" (`Passed, 5.) others Idle;
  check "resolve" (`Passed, 2.) others Resolve;
  check "total before it" (`Within, 4.) [Some Idle, 5.; Some Total, 4.; None, 3.] Idle;
  check "total at the same moment" (`Within, 5.) [Some Idle, 5.; Some Total, 5.] Idle;
  check "one of two" (`Passed, 3.) [Some Total, 9.; Some Idle, 5.; Some Idle, 3.] Idle

(* Eio rounds each length down, so two lengths can end 1 ns before their sum or
   after it. That is the same moment, for [pass] too. *)
let test_rounding _env =
  let after first second total =
    let clock = Clock.create () in
    Eio.Switch.run @@ fun sw ->
    let wait limit length = Fiber.fork_daemon ~sw (fun () -> Mono.sleep (Clock.mono ~limit clock) length; Fiber.await_cancel ()) in
    let of_ms ms = float_of_int ms /. 1000. in
    wait Total (of_ms total);
    Clock.advance clock (of_ms first);
    wait Idle (of_ms second);
    let due limit = List.assoc (Some limit) (Clock.waits clock) in
    let apart = Int64.compare (Mtime.to_uint64_ns (due Total)) (Mtime.to_uint64_ns (due Idle)) in
    apart, Clock.pass clock ~within:Total Idle in
  let lengths = [8152, 8152; 8155, 8155] @ List.concat_map (fun first -> List.init 1500 (fun n -> first, 7 * n + 5001)) [10_000; 8152] in
  let equal = List.map (fun (first, second) -> (first, second), after first second (first + second)) lengths in
  List.iter (fun apart ->
    Alcotest.(check bool) (Printf.sprintf "there are such lengths: %d" apart) true (List.exists (fun (_, (a, _)) -> a = apart) equal))
    [-1; 0; 1];
  let wrong expected = List.filter_map (fun ((first, second), (_, result)) ->
    if result = expected then None else Some (Printf.sprintf "%d + %d ms" first second)) in
  strings "total at the same moment" [] (wrong `Within equal);
  strings "total 1 ms later" [] (wrong `Passed
    (List.map (fun (first, second) -> (first, second), after first second (first + second + 1)) lengths))

(* A wait that begins 1 ns before its due time begins at its due time. *)
let test_begins_due _env =
  let clock = Clock.create () in
  Clock.advance clock 1.;
  let due = Option.get (Mtime.add_span (Clock.now clock) Mtime.Span.ns) in
  let ended = Fiber.first (fun () -> Mono.sleep_until (Clock.mono ~limit:Total clock) due; true) (fun () -> settle (); false) in
  Alcotest.(check bool) "it ends" true ended;
  Alcotest.(check bool) "not before its due time" true (Mtime.compare (Clock.now clock) due >= 0);
  strings "nothing waits" [] (names clock)

(* [pass] knows that [within] has passed, however that came about. *)
let test_within_passed _env =
  let ends name use =
    let clock = Clock.create () in
    let pass () = Some (Clock.pass clock ~within:Total Idle) in
    Alcotest.(check (option passed)) name (Some `Within)
      (Fiber.first (fun () -> use clock pass) (fun () -> settle (); None)) in
  let begin_due clock = Mono.sleep_until (Clock.mono ~limit:Total clock) (Clock.now clock) in
  ends "it began already due" (fun clock pass -> begin_due clock; pass ());
  ends "so while pass waits" (fun clock pass -> fst (Fiber.pair pass (fun () -> begin_due clock)));
  ends "a move by a length while pass waits" (fun clock pass ->
    fst (Fiber.pair pass (fun () ->
      Fiber.both (fun () -> Mono.sleep (Clock.mono ~limit:Total clock) 1.) (fun () -> Clock.advance clock 2.))))

(* Not before both exist, and nothing after [within]. *)
let test_not_yet _env =
  let clock = Clock.create () in
  let start = Clock.now clock in
  Eio.Switch.run @@ fun sw ->
  let result = Fiber.fork_promise ~sw (fun () -> Clock.pass clock ~within:Total Idle) in
  let wait ?limit length = Fiber.fork_daemon ~sw (fun () -> Mono.sleep (Clock.mono ?limit clock) length; Fiber.await_cancel ()) in
  let waits_still name = settle (); Alcotest.(check bool) name false (Promise.is_resolved result); seconds name 0. (since start clock) in
  waits_still "no wait";
  wait 1.; waits_still "one without a name";
  wait ~limit:Resolve 1.; waits_still "one for another limit";
  wait ~limit:Idle 2.; waits_still "no total limit yet";
  wait ~limit:Total 3.;
  Alcotest.check passed "both" `Passed (Promise.await_exn result);
  wait ~limit:Idle 5.;
  Alcotest.check passed "total" `Within (Clock.pass clock ~within:Total Idle);
  seconds "to total" 3. (since start clock);
  Alcotest.check passed "after it" `Within (Clock.pass clock ~within:Total Idle);
  seconds "nothing moves" 3. (since start clock);
  strings "the idle wait goes on" ["idle"] (List.filter (( = ) "idle") (names clock))

(* An engine that reads byte by byte, with a new limit for each read, has read
   everything before the limit passes. A wait for a limit that has begun again
   is the one that counts. *)
let test_taken_first _env =
  let clock = Clock.create () in
  let start = Clock.now clock in
  Eio.Switch.run @@ fun sw ->
  let source, sink = Eio_unix.pipe sw in
  let taken = ref 0 in
  let rec engine () =
    let limit = Eio.Time.Timeout.seconds (Clock.mono ~limit:Idle clock) 20. in
    match Eio.Time.Timeout.run limit (fun () -> Ok (Eio.Flow.single_read source (Cstruct.create 1))) with
    | Ok n -> taken := !taken + n; engine ()
    | Error `Timeout -> !taken in
  let total = Eio.Time.Timeout.seconds (Clock.mono ~limit:Total clock) 60. in
  let step () = Eio.Flow.copy_string (String.make 500 'x') sink; Clock.silence clock ~within:Total Idle in
  Alcotest.(check int) "all of it" 500 (Fiber.first engine (fun () -> match Eio.Time.Timeout.run_exn total step with (_ : int) -> 0));
  seconds "one limit" 20. (since start clock)

(* The process runner's kind of idle limit: when it falls due, and there was
   progress meanwhile, it begins again from that progress. *)
let test_again _env =
  let run ~total =
    let clock = Clock.create () in
    let start = Clock.now clock and last = ref (Clock.now clock) in
    let rec idle () =
      let seen = !last in
      Mono.sleep_until (Clock.mono ~limit:Idle clock)
        (Option.get (Mtime.add_span seen (Option.get (Mtime.Span.of_float_ns 30e9))));
      if Mtime.equal seen !last then "idle" else idle () in
    let result = Fiber.any [
      idle;
      (fun () -> Mono.sleep (Clock.mono ~limit:Total clock) total; "total");
      (fun () -> Clock.advance clock 10.; last := Clock.now clock; Clock.silence clock ~within:Total Idle)] in
    result, since start clock in
  let check name expected total = Alcotest.(check (pair string (float 0.))) name expected (run ~total) in
  check "ten seconds later" ("idle", 40.) 60.;
  check "total comes first" ("total", 35.) 35.;
  check "at the same moment" ("total", 40.) 40.

let test_isolated env =
  let one = Clock.create () and other = Clock.create () in
  let start = Clock.now other in
  Eio.Switch.run @@ fun sw ->
  let woken = ref false in
  Fiber.fork_daemon ~sw (fun () -> Mono.sleep (Clock.mono ~limit:Idle other) 1.; woken := true; Fiber.await_cancel ());
  Clock.advance one 100.;
  settle ();
  Alcotest.(check bool) "the other's wait goes on" false !woken;
  seconds "and its clock stands" 0. (since start other);
  (* Many at once, also in other domains. *)
  let own number =
    let clock = Clock.create () in
    let start = Clock.now clock in
    for _ = 1 to 20 do
      let limit = Eio.Time.Timeout.seconds (Clock.mono ~limit:Idle clock) (float_of_int number) in
      Fiber.first (fun () -> Mono.sleep (Clock.mono ~limit:Total clock) 1e6)
        (fun () -> Fiber.first (fun () -> ignore (Eio.Time.Timeout.run limit Fiber.await_cancel : (unit, _) result))
          (fun () -> Clock.silence clock ~within:Total Idle))
    done;
    since start clock in
  let domain first = Eio.Domain_manager.run (Eio.Stdenv.domain_mgr env) (fun () ->
    Fiber.List.map own (List.init 5 (fun n -> first + n))) in
  let results = Fiber.List.map domain [1; 11; 21] in
  Alcotest.(check (list (list (float 0.)))) "each its own time"
    (List.map (fun first -> List.init 5 (fun n -> 20. *. float_of_int (first + n))) [1; 11; 21]) results

(* {2 The process manager} *)

let open_descriptors = Descriptors.count

let status = Alcotest.testable Eio.Process.pp_status ( = )

type ends = { process : [`Generic | `Unix] Eio.Process.ty Eio.Std.r;
              input : Eio_unix.sink_ty Eio.Std.r; output : Eio_unix.source_ty Eio.Std.r }

(* As the engines do it: pipes on the switch, and the other ends are closed
   after the start. *)
let spawn ~sw ?(arguments = ["name"; "x"]) step =
  let child_input, input = Eio_unix.pipe sw and output, child_output = Eio_unix.pipe sw in
  let process = Eio_unix.Process.spawn_unix ~sw (Process.manager step) ~env:[||] ~executable:"/nonexistent"
      ~fds:[0, Eio_unix.Resource.fd child_input, `Blocking; 1, Eio_unix.Resource.fd child_output, `Blocking] arguments in
  Eio.Flow.close child_input; Eio.Flow.close child_output;
  { process; input; output }

let test_answer _env =
  let before = open_descriptors () in
  let large = String.make 300_000 'l' in
  Eio.Switch.run (fun sw ->
    let ends = spawn ~sw ~arguments:["name"; "one"; "two"] (fun t ->
      strings "arguments" ["name"; "one"; "two"] (Process.arguments t);
      let word = Process.read_exactly t 0 5 in
      Process.drain t 0;
      Process.write t 1 ""; Process.write t 1 word; Process.write t 1 large;
      `Exited 7) in
    Alcotest.(check int) "process number" 0x7fffffff (Eio.Process.pid ends.process);
    (* The step waits for pipes, not the domain. *)
    let text, () = Fiber.pair (fun () -> Eio.Flow.read_all ends.output)
        (fun () -> Eio.Flow.copy_string ("hello" ^ large) ends.input; Eio.Flow.close ends.input) in
    Alcotest.(check bool) "output" true (text = "hello" ^ large);
    Alcotest.check status "exit status" (`Exited 7) (Eio.Process.await ends.process :> Eio.Process.status);
    Alcotest.(check int) "only the engine's end is left" (before + 1) (open_descriptors ());
    Eio.Process.signal ends.process Sys.sigkill;
    Alcotest.check status "a later signal changes nothing" (`Exited 7) (Eio.Process.await ends.process :> Eio.Process.status));
  Alcotest.(check int) "descriptors" before (open_descriptors ())

(* The other way in, as the outbound engine starts its helper. *)
let test_spawn _env =
  Eio.Switch.run @@ fun sw ->
  let child_input, input = Eio_unix.pipe sw and output, child_output = Eio_unix.pipe sw in
  let process = Eio.Process.spawn ~sw (Process.manager (fun t ->
      let text = Process.read_exactly t 0 2 in
      (match Process.read_exactly t 0 1 with
       | (_ : string) -> Alcotest.fail "more" | exception End_of_file -> ());
      (match Process.write t 5 "x" with () -> Alcotest.fail "no such number" | exception Invalid_argument _ -> ());
      Process.write t 1 text; `Exited 0))
      ~executable:"/nonexistent" ~stdin:child_input ~stdout:child_output ~stderr:child_output ~env:[||] ["x"] in
  Eio.Flow.close child_input; Eio.Flow.close child_output;
  Eio.Flow.copy_string "ab" input; Eio.Flow.close input;
  Alcotest.(check string) "output" "ab" (Eio.Flow.read_all output);
  Alcotest.check status "exit status" (`Exited 0) (Eio.Process.await process :> Eio.Process.status)

(* The duplicates are closed before the status is known, not soon after. *)
let test_closed_first _env =
  let check name status_of step =
    Eio.Switch.run @@ fun sw ->
    let before = open_descriptors () in
    let ends = spawn ~sw step in
    let status_is = status_of ends in
    Alcotest.(check int) (name ^ ": only the engine's two ends") (before + 2) (open_descriptors ());
    ignore (status_is : Eio.Process.exit_status) in
  check "an answer" (fun ends -> Eio.Process.await ends.process) (fun t -> Process.write t 1 "x"; `Exited 0);
  check "a signal" (fun ends -> settle (); Eio.Process.signal ends.process Sys.sigterm; Eio.Process.await ends.process)
    (fun t -> Process.drain t 0; `Exited 0)

(* A real program that is started meanwhile gets none of them: it would keep a
   pipe open whose end the engine waits for. *)
let test_not_inherited _env =
  let inherited () =
    let listed = Unix.open_process_args_in "/bin/ls" [| "ls"; "/dev/fd" |] in
    let names = In_channel.input_all listed in
    Alcotest.(check bool) "ls" true (Unix.close_process_in listed = Unix.WEXITED 0);
    names in
  let before = inherited () in
  Eio.Switch.run @@ fun sw ->
  let ends = spawn ~sw (fun t -> Process.drain t 0; `Exited 0) in
  settle ();
  Alcotest.(check string) "descriptors of a real program" before (inherited ());
  Eio.Flow.close ends.input;
  Alcotest.check status "the step went on" (`Exited 0) (Eio.Process.await ends.process :> Eio.Process.status)

let silent ended t = Fun.protect ~finally:(fun () -> incr ended) (fun () -> ignore (Process.read_exactly t 0 1); Fiber.await_cancel ())

(* However a step ends, its duplicates are closed and its status is known. *)
let test_ends _env =
  let before = open_descriptors () in
  let ended = ref 0 in
  let after name use =
    let steps = !ended in
    use ();
    Alcotest.(check int) (name ^ ": the step has ended") (steps + 1) !ended;
    Alcotest.(check int) (name ^ ": descriptors") before (open_descriptors ()) in
  let known name expected process =
    Alcotest.check status (name ^ ": status") expected (Eio.Process.await process :> Eio.Process.status) in
  after "signal" (fun () -> Eio.Switch.run @@ fun sw ->
    let ends = spawn ~sw (silent ended) in
    settle ();
    Eio.Process.signal ends.process 0;
    settle ();
    Alcotest.(check int) "signal 0 only asks" 0 !ended;
    Eio.Process.signal ends.process Sys.sigterm;
    known "signal" (`Signaled Sys.sigterm) ends.process;
    Alcotest.(check string) "the output has ended" "" (Eio.Flow.read_all ends.output);
    Alcotest.(check int) "closed with the step" (before + 2) (open_descriptors ()));
  after "end of the switch" (fun () ->
    let ends = Eio.Switch.run (fun sw -> let ends = spawn ~sw (silent ended) in settle (); ends) in
    known "end of the switch" (`Signaled Sys.sigkill) ends.process);
  after "failure of the switch" (fun () ->
    let kept = ref None in
    Alcotest.check_raises "failure" Exit (fun () ->
      Eio.Switch.run (fun sw -> kept := Some (spawn ~sw (silent ended)); settle (); raise Exit));
    known "failure of the switch" (`Signaled Sys.sigkill) (Option.get !kept).process);
  after "cancellation" (fun () ->
    Fiber.first (fun () -> Eio.Switch.run (fun sw -> ignore (spawn ~sw (silent ended)); Fiber.await_cancel ())) settle);
  after "during a move" (fun () ->
    let clock = Clock.create () in
    Fiber.first (fun () -> Eio.Switch.run (fun sw ->
        Fiber.fork ~sw (fun () -> Mono.sleep (Clock.mono ~limit:Total clock) 2.);
        Fiber.fork ~sw (fun () -> Mono.sleep (Clock.mono ~limit:Idle clock) 1.);
        ignore (spawn ~sw (fun _ -> Fun.protect ~finally:(fun () -> incr ended) (fun () -> Clock.silence clock ~within:Total Idle)));
        Fiber.await_cancel ())) Fiber.yield);
  after "an exception" (fun () ->
    Alcotest.check_raises "it fails the switch" Not_found (fun () ->
      Eio.Switch.run (fun sw -> ignore (spawn ~sw (fun _ -> settle (); incr ended; raise Not_found)); Fiber.await_cancel ())))

(* The double hears of its own faults, also of one in the start, which an engine
   takes for a program that does not start. *)
let test_told _env =
  let before = open_descriptors () in
  let told = ref [] in
  let start ~sw ?(fds = []) step =
    ignore (Eio_unix.Process.spawn_unix ~sw (Process.manager ~raised:(fun fault _ -> told := fault :: !told) step)
              ~env:[||] ~executable:"x" ~fds ["x"]) in
  let check name expected = Alcotest.(check int) name expected (List.length !told); told := [] in
  Alcotest.check_raises "a step" Not_found (fun () ->
    Eio.Switch.run (fun sw -> start ~sw (fun _ -> raise Not_found); Fiber.await_cancel ()));
  Alcotest.(check bool) "its exception" true (!told = [Not_found]);
  check "once" 1;
  let begun = ref false in
  Eio.Switch.run (fun sw ->
    let input, output = Eio_unix.pipe sw in
    Eio.Flow.close input;
    match start ~sw ~fds:[1, Eio_unix.Resource.fd output, `Blocking; 0, Eio_unix.Resource.fd input, `Blocking]
            (fun _ -> begun := true; `Exited 0) with
    | () -> Alcotest.fail "it began" | exception Invalid_argument _ -> ());
  check "the start" 1;
  Alcotest.(check bool) "no step" false !begun;
  Eio.Switch.run (fun sw -> start ~sw (fun _ -> Fiber.await_cancel ()); settle ());
  check "the end of the switch" 0;
  Alcotest.check_raises "a cancelled switch" Exit (fun () ->
    Eio.Switch.run (fun sw -> Eio.Switch.fail sw Exit; start ~sw (fun _ -> `Exited 0)));
  check "a cancellation" 0;
  Alcotest.(check int) "descriptors" before (open_descriptors ())

(* Nothing begins on a switch that has been cancelled. *)
let test_late _env =
  let before = open_descriptors () in
  let begun = ref false in
  let step _ = begun := true; `Exited 0 in
  Alcotest.check_raises "cancelled" Exit (fun () ->
    Eio.Switch.run @@ fun sw ->
    Eio.Switch.fail sw Exit;
    match Eio_unix.Process.spawn_unix ~sw (Process.manager step) ~env:[||] ~executable:"x" ~fds:[0, Eio_unix.Fd.stdin, `Blocking] ["x"] with
    | _ -> Alcotest.fail "it began"
    | exception Eio.Cancel.Cancelled _ -> ());
  Alcotest.(check bool) "no step" false !begun;
  Alcotest.(check int) "descriptors" before (open_descriptors ())

let () = Alcotest.run "scripted"
  ["clock", [test "stands still" test_still; test "order" test_order; test "a cancelled wait" test_cancelled;
             test "no waiter" test_no_waiter; test "a limit before the end" test_limit_first;
             test "the choice of the wait" test_choice;
             test "rounded lengths" test_rounding; test "begun when due" test_begins_due;
             test "within has passed" test_within_passed; test "not yet, and no more" test_not_yet;
             test "taken first" test_taken_first; test "again after progress" test_again; test "two clocks" test_isolated];
   "process", [test "an answer" test_answer; test "spawn" test_spawn; test "every way out" test_ends;
               test "closed before the status" test_closed_first; test "not inherited" test_not_inherited;
               test "a cancelled switch" test_late; test "its own faults" test_told]]
