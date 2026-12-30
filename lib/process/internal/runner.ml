module N = Installation
module P = Program
module Promise = Eio.Promise
module Fiber = Eio.Fiber
module Flow = Eio.Flow

type cleanup = Tree_clean | Group_clean
type result = { exit_status : int; stdout : string; stderr : string; duration_ms : int; cleanup : cleanup }
type run_end = { program : string; outcome : string; cleanup : cleanup option }

(* [lost]: one of the kept slots counts against the cap of the process. *)
type slots = { held : int Atomic.t; lost : bool Atomic.t }

type limit = Idle_limit | Total_limit

type world = {
  env : Eio_unix.Stdenv.base; limiting : limit -> Eio.Time.Mono.ty Eio.Std.r -> Eio.Time.Mono.ty Eio.Std.r;
  starting : P.declaration -> P.Recorded.t -> unit; refused : Error.t -> unit }

(* [world] is the default one until a run puts in the one that [new_world]
   makes for it. [process_slots] counts for the cap of the process. *)
type t = {
  world : world; new_world : unit -> world; process_slots : int Atomic.t;
  environment : Framework_core.Configuration.environment;
  registry : Registry.t; installation : N.t; on_end : run_end -> unit; observer_failures : int Atomic.t;
  slots : (string * slots) list;
  closing : unit Promise.t; close : unit Promise.u;
  running : int Atomic.t; ended : Eio.Condition.t;
}

let environment t = t.environment
let installation t = t.installation
let running t = Atomic.get t.running
let observer_failures t = Atomic.get t.observer_failures

let process_slots = Atomic.make 0
let process_slots_held () = Atomic.get process_slots
let slots_held t name = Atomic.get (List.assoc name t.slots).held

let ready_s = 5.0
let frame_s = 5.0
let stop_s = 7.0  (* application_wait_ms of guard.c *)
let exit_s = 1.0
let drain_s = 0.5
let stop_again_s = 0.01
let guard_environment = [| "LC_ALL=C" |]

(* {2 Time} *)

let clock t = Eio.Stdenv.mono_clock t.world.env
let now t = Eio.Time.Mono.now (clock t)
let of_ms ms = float_of_int ms /. 1000.
let since t start = Mtime.span start (now t)

let sleep_until ?limit t start seconds =
  let left = seconds -. Mtime.Span.to_float_ns (since t start) /. 1e9 in
  let clock = match limit with Some limit -> t.world.limiting limit (clock t) | None -> clock t in
  if left > 0. then Eio.Time.Mono.sleep clock left

(* When something held the domain, a limit can be found passed although what it
   waits for has been there for long: Eio serves the timers that are due first,
   one in each round of its scheduler, and only then looks at the descriptors.
   The timers of every other fiber can fall due during a hold, so counting
   rounds would not do. [marker] is a pipe that is always ready for writing:
   once a wait for it returns, Eio has looked at the descriptors. The other fibers
   need some such looks to take what is there (a report, its end, the guard's
   exit), and a further hold can cost one. The sleep only bounds a look when the
   timers of the application never let Eio come to its descriptors; it is served
   after every timer that was already due.

   With io_uring a cancelled wait for a descriptor also ends only when Eio comes to
   what the kernel has completed. So a look never cancels the wait for [marker]:
   that belongs to a fiber of the run, and a look only waits for its promise. A
   wait that a look has left is taken over by the next one: its end, too, shows that
   Eio has looked since then. *)
let looks = 20
let look_s = 0.1

type marker = { fd : Unix.file_descr; sw : Eio.Switch.t; mutable waiting : unit Promise.t option }

let looked marker = match marker.waiting with
  | Some wait when not (Promise.is_resolved wait) -> wait
  | Some _ | None ->
      let wait, ended = Promise.create () in
      marker.waiting <- Some wait;
      Fiber.fork_daemon ~sw:marker.sw (fun () ->
        Eio_unix.await_writable marker.fd; Promise.resolve ended (); `Stop_daemon);
      wait

let look_around t marker =
  for _ = 1 to looks do
    Fiber.first (fun () -> Promise.await (looked marker)) (fun () -> Eio.Time.Mono.sleep (clock t) look_s)
  done

(* An empty pipe without a reader. If another domain just then starts a process
   that gets the other end too, it is empty all the same. It is closed after the
   last fiber of the run's switch. *)
let with_marker use =
  let reader, fd = Unix.pipe ~cloexec:true () in
  Fun.protect ~finally:(fun () -> Unix.close fd) (fun () ->
    Unix.close reader;
    Eio.Switch.run ~name:"process run" (fun sw -> use sw { fd; sw; waiting = None }))

(* The bound of a wait for the guard. Also when it passes on time: the timers of
   the application can keep Eio from its descriptors without any hold. *)
let bound t marker start seconds =
  sleep_until t start seconds;
  look_around t marker

(* {2 Stopping} *)

type cause = Idle | Total | Too_large | Cancelled | Closing

(* The first cause stays. *)
type stop = { asked : cause Promise.t; ask : cause -> unit }
let stop () =
  let asked, ask = Promise.create () in
  { asked; ask = fun cause -> ignore (Promise.try_resolve ask cause : bool) }

(* {2 The guard} *)

type guard = {
  process : [`Generic | `Unix] Eio.Process.ty Eio.Std.r;
  input : Eio_unix.sink_ty Eio.Std.r; output : Eio_unix.source_ty Eio.Std.r; errors : Eio_unix.source_ty Eio.Std.r;
  control : Eio_unix.sink_ty Eio.Std.r; report : Eio_unix.source_ty Eio.Std.r;
}

(* Every stream is a real descriptor: for another flow Eio would add a copying
   fiber that the switch waits for (outbound-01 E9). [sw] kills the guard before
   it closes the streams, because it runs its hooks in reverse order. The
   engine's ends do not block, which both of Eio's backends also do by
   themselves. *)
let start_guard t sw (launch : N.launch) admitted declared =
  let child_input, input = Eio_unix.pipe sw in
  let output, child_output = Eio_unix.pipe sw in
  let errors, child_errors = Eio_unix.pipe sw in
  let child_control, control = Eio_unix.pipe sw in
  let report, child_report = Eio_unix.pipe sw in
  let program = Eio_unix.Fd.of_unix ~sw ~close_unix:false launch.descriptor in
  let given number flow = number, Eio_unix.Resource.fd flow, `Blocking in
  t.world.starting declared (P.recorded admitted);
  let process = Eio_unix.Process.spawn_unix ~sw (Eio.Stdenv.process_mgr t.world.env)
      ~cwd:Eio.Path.(Eio.Stdenv.fs t.world.env / launch.working_directory)
      ~fds:[given 0 child_input; given 1 child_output; given 2 child_errors; given 3 child_control;
            given 4 child_report; 5, program, `Blocking]
      ~env:guard_environment ~executable:launch.guard [launch.guard; "--run"] in
  Flow.close child_input; Flow.close child_output; Flow.close child_errors;
  Flow.close child_control; Flow.close child_report;
  let ends flow = Eio_unix.Fd.use_exn "nonblocking" (Eio_unix.Resource.fd flow) Unix.set_nonblock in
  ends input; ends output; ends errors; ends control; ends report;
  { process; input; output; errors; control; report }

(* {2 The streams} *)

type output = { flow : Eio_unix.source_ty Eio.Std.r; limit : int; data : Buffer.t;
                mutable over : bool; mutable finished : bool }

let output flow limit = { flow; limit; data = Buffer.create 4096; over = false; finished = false }

(* What follows the first byte over the limit is read and dropped: the end of
   the stream still has to be seen. *)
let take output ~stop text =
  if not output.over then
    if Buffer.length output.data + String.length text <= output.limit then Buffer.add_string output.data text
    else (output.over <- true; Buffer.reset output.data; stop.ask Too_large)

(* The engine reads and writes these pipes itself and leaves only the waiting to
   Eio. It has to look at the outputs once more at the end without waiting, and a
   read of Eio's that is still under way at that moment would take bytes out of
   their order. *)

(* The next bytes that are there. *)
let chunk = 65536
let rec read_now fd buffer = match Unix.read fd buffer 0 (Bytes.length buffer) with
  | 0 -> `End
  | n -> `Data (Bytes.sub_string buffer 0 n)
  | exception Unix.Unix_error (Unix.EINTR, _, _) -> read_now fd buffer
  | exception Unix.Unix_error ((Unix.EAGAIN | Unix.EWOULDBLOCK), _, _) -> `Nothing

(* How much the pipe takes now, perhaps nothing. *)
let rec write_now fd text offset length = match Unix.single_write_substring fd text offset length with
  | n -> n
  | exception Unix.Unix_error (Unix.EINTR, _, _) -> write_now fd text offset length
  | exception Unix.Unix_error ((Unix.EAGAIN | Unix.EWOULDBLOCK), _, _) -> 0

let with_flow flow name f = Eio_unix.Fd.use_exn name (Eio_unix.Resource.fd flow) f

let ready guard =
  let byte = Bytes.create 1 in
  with_flow guard.report "ready" @@ fun fd ->
  let rec from () =
    Eio_unix.await_readable fd;
    match read_now fd byte with `Data text -> text = "R" | `End -> false | `Nothing -> from () in
  from ()

(* One look at an output. *)
let look output fd buffer ~stop ~progress = match read_now fd buffer with
  | `Data text -> progress (); take output ~stop text; true
  | `End -> output.finished <- true; false
  | `Nothing -> false

let read_output output ~stop ~progress =
  let buffer = Bytes.create chunk in
  with_flow output.flow "read" @@ fun fd ->
  while not output.finished do
    Eio_unix.await_readable fd;
    ignore (look output fd buffer ~stop ~progress : bool)
  done

(* [times] at most, as long as something is there. *)
let look_now output times ~stop ~progress =
  let buffer = Bytes.create chunk in
  let rec next left fd = if left > 0 && look output fd buffer ~stop ~progress then next (left - 1) fd in
  if not output.finished then with_flow output.flow "look" (next times)

(* N3: what is there when the time is up still counts, for example when the
   domain was held meanwhile. A stream that has neither data nor an end is open.
   A writer outside the tree could go on for ever, so the looks are counted.
   The number decides nothing about truth, whatever it is: only the end of the
   stream makes it finished, so stopping early can only turn a good run into
   [Cleanup_unconfirmed], never a cut output into a result, and any number ends
   the loop. This one is 2 MiB, more than a pipe holds by default (64 KiB) or
   an ordinary user may ask for on Linux (1 MiB). *)
let last_looks = 32

(* In small pieces, so that a program that reads slowly shows progress. A
   program may close its input early. Only a pipe that Eio reports as writable is
   written to: on macOS a pipe can take more than that, which is no sign of a
   program that reads. *)
let piece = 4096
let write_input flow text ~progress =
  let rec from fd sent =
    let left = String.length text - sent in
    if left > 0 then (
      Eio_unix.await_writable fd;
      let n = write_now fd text sent (min piece left) in
      if n > 0 then progress ();
      from fd (sent + n)) in
  (try with_flow flow "write" (fun fd -> from fd 0) with Unix.Unix_error _ -> ());
  Flow.close flow

(* {2 An exchange} *)

(* How a run ended; [None] for [outcome]: its caller was cancelled. *)
type ended = { outcome : (result, Error.t) Stdlib.result option; clean : cleanup option }

let unconfirmed = { outcome = Some (Error Error.Cleanup_unconfirmed); clean = None }

(* The guard's report and exit status, or [None] when one of the bounds passed.
   The report counts only with its end. Once the guard has ended, all of it is in
   the pipe and is read without waiting for Eio to look there. *)
let await_guard t guard ~marker ~stop ~started ~framed =
  let one, one_ended = Promise.create () and both, both_ended = Promise.create () in
  let text = Buffer.create 128 and complete = ref false and status = ref None in
  let seen () =
    let resolve promise = ignore (Promise.try_resolve promise () : bool) in
    if !complete || Option.is_some !status then resolve one_ended;
    if !complete && Option.is_some !status then resolve both_ended in
  let buffer = Bytes.create 256 in
  let more fd = not !complete && match read_now fd buffer with
    | `Data data -> if Buffer.length text <= Record.limit then Buffer.add_string text data; true
    | `End -> complete := true; seen (); false
    | `Nothing -> false in
  let rec at_once left fd = if left > 0 && more fd then at_once (left - 1) fd in
  let goes_on work () = work (); Fiber.await_cancel () in
  let passes wait () = wait (); None in
  Fiber.any [
    (fun () -> Promise.await both; Option.map (fun status -> Buffer.contents text, status) !status);
    goes_on (fun () -> with_flow guard.report "report" @@ fun fd ->
      while not !complete do Eio_unix.await_readable fd; ignore (more fd : bool) done);
    goes_on (fun () ->
      status := Some (Eio.Process.await guard.process);
      with_flow guard.report "last report" (at_once last_looks);
      seen ());
    passes (fun () ->
      sleep_until t started frame_s;
      if not (framed ()) then look_around t marker;
      if framed () then Fiber.await_cancel ());
    passes (fun () -> ignore (Promise.await stop.asked : cause); bound t marker (now t) stop_s);
    passes (fun () -> Promise.await one; bound t marker (now t) exit_s)]

let judge (declared : P.declaration) (launch : N.launch) ~stop ~duration_ms ~output ~errors record =
  let clean = match launch.containment with N.Tree -> Tree_clean | N.Group -> Group_clean in
  let failed error = { outcome = Some (Error error); clean = Some clean } in
  let after error = failed (match declared.effect_kind with
    | P.Read_only -> error | P.Effectful -> Error.Outcome_unknown) in
  match record with
  | _ when not (output.finished && errors.finished) -> unconfirmed
  | Record.Not_executed -> failed Error.Start_failed
  | Record.Ran _ when output.over || errors.over -> after Error.Output_too_large
  | Record.Ran { ending = Record.Deadline; _ } -> after (Error.Timeout Error.Total)
  | Record.Ran { ending = Record.Stopped; _ } ->
      (match Promise.peek stop.asked with
       | Some Idle -> after (Error.Timeout Error.Idle)
       | Some Total -> after (Error.Timeout Error.Total)
       | Some Too_large -> after Error.Output_too_large
       | Some Closing -> failed Error.Outcome_unknown
       | Some Cancelled when declared.effect_kind = P.Effectful -> failed Error.Outcome_unknown
       | Some Cancelled -> { outcome = None; clean = Some clean }
       | None -> unconfirmed (* a stop that nobody asked for: not the guard's word *))
  | Record.Ran { ending = Record.Ended; finish = Record.Signaled _; _ } -> after Error.Signaled
  | Record.Ran { ending = Record.Ended; finish = Record.Exited status; children } ->
      if not (List.mem status declared.accepted_exits) then after (Error.Exit_refused status)
      else if children then after Error.Left_children
      else { outcome = Some (Ok { exit_status = status; stdout = Buffer.contents output.data;
                                  stderr = Buffer.contents errors.data; duration_ms; cleanup = clean });
             clean = Some clean }

(* From the first byte of the frame on. *)
let exchange t guard (launch : N.launch) (admitted : P.admitted) (declared : P.declaration) ~marker ~stop =
  let started = now t in
  let last = ref started in
  let progress () = last := now t in
  let frame = Frame.encode launch declared admitted.argv in
  (* As much as fits, which is mostly all of it: the guard waits only 3 s for
     the rest, however long the domain is held after this. *)
  let sent = ref (with_flow guard.control "start" (fun fd -> write_now fd frame 0 (String.length frame))) in
  let whole () = !sent = String.length frame in
  let send_more fd = if not (whole ()) then sent := !sent + write_now fd frame !sent (String.length frame - !sent) in
  let send_frame () =
    with_flow guard.control "frame" @@ fun fd ->
    while not (whole ()) do Eio_unix.await_writable fd; send_more fd done in
  (* A stop must not wait for Eio to look at a descriptor, which the timers of the
     application can put off for ever: it is written at once, and tried again by
     the clock while the pipe is full. The rest of the frame comes first. *)
  let send_stop () =
    ignore (Promise.await stop.asked : cause);
    with_flow guard.control "stop" @@ fun fd ->
    let rec send () =
      send_more fd;
      if not (whole () && write_now fd Frame.stop 0 (String.length Frame.stop) > 0) then (
        Eio.Time.Mono.sleep (clock t) stop_again_s;
        send ()) in
    send () in
  let output = output guard.output declared.limits.max_stdout
  and errors = output guard.errors declared.limits.max_stderr in
  (* What the program did while the domain was held has to be seen by the fibers
     of the streams before it is called idle. *)
  let rec idle () =
    let seen = !last in
    sleep_until ~limit:Idle_limit t seen (of_ms declared.timeouts.idle_ms);
    look_around t marker;
    if Mtime.equal seen !last then stop.ask Idle else idle () in
  let read, all_read = Promise.create () in
  let meanwhile work () = (try work () with Eio.Io _ | Unix.Unix_error _ -> ()); Fiber.await_cancel () in
  let duration_ms = ref 0 in
  let record = Fiber.any [
    meanwhile (fun () ->
      Fiber.both (fun () -> read_output output ~stop ~progress) (fun () -> read_output errors ~stop ~progress);
      Promise.resolve all_read ());
    (fun () ->
      let report = Fiber.any [
        meanwhile send_frame;
        meanwhile send_stop;
        meanwhile (fun () -> write_input guard.input admitted.stdin ~progress);
        meanwhile idle;
        meanwhile (fun () -> sleep_until ~limit:Total_limit t started (of_ms declared.timeouts.total_ms); stop.ask Total);
        (fun () -> await_guard t guard ~marker ~stop ~started ~framed:whole)] in
      duration_ms := int_of_float (Mtime.Span.to_float_ns (since t started) /. 1e6);
      let record = match report with
        | Some (text, `Exited 0) -> Record.parse launch.containment text
        | Some (_, (`Exited _ | `Signaled _)) | None -> None in
      if Option.is_some record then
        Fiber.first (fun () -> Promise.await read) (fun () -> Eio.Time.Mono.sleep (clock t) drain_s);
      record)] in
  match record with
  | None -> unconfirmed
  | Some record ->
      look_now output last_looks ~stop ~progress;
      look_now errors last_looks ~stop ~progress;
      judge declared launch ~stop ~duration_ms:!duration_ms ~output ~errors record

(* {2 A run} *)

let ( let* ) = Stdlib.Result.bind
let runner_ended = Error.Program_disabled Error.Guard_refused

(* Asked for at admission and again just before the start: the runner is open,
   the program enabled and unchanged, and the scope admits it. *)
let admissible t scope (declared : P.declaration) =
  if Promise.is_resolved t.closing then Error runner_ended
  else
    let* launch = N.admit t.installation declared.name in
    let now_ms = Int64.of_float (Eio.Time.now (Eio.Stdenv.clock t.world.env) *. 1000.) in
    let* () = Scope.admits scope ~environment:t.environment ~now_ms declared.name in
    Ok launch

type verdict =
  | Nothing_ran of Error.t option  (* [None]: the caller was cancelled *)
  | Ended of ended

let guarded t scope launch admitted declared ~stop =
  let started = ref false in
  let not_started = function
    | Cancelled -> Nothing_ran None
    | Idle | Total | Too_large | Closing -> Nothing_ran (Some runner_ended) in
  match
    with_marker @@ fun sw marker ->
    match Fiber.any [
      (fun () ->
        let guard = start_guard t sw launch admitted declared in
        if ready guard then `Ready guard else `Broken);
      (fun () -> bound t marker (now t) ready_s; `Broken);
      (fun () -> `Stopped (Promise.await stop.asked))] with
    | `Broken -> Nothing_ran (Some Error.Guard_broken)
    | `Stopped cause -> not_started cause
    | `Ready guard ->
        let again = admissible t scope declared in
        match Promise.peek stop.asked, again with
        | Some cause, _ -> not_started cause
        | None, Error error -> t.world.refused error; Nothing_ran (Some error)
        | None, Ok launch ->
            started := true;
            Ended (exchange t guard launch admitted declared ~marker ~stop)
  with
  | verdict -> verdict
  (* Failed system calls, and whatever else goes wrong in here. The switch has
     killed the guard. No exception leaves, because it could say more than a
     code and less than the truth. *)
  | exception _ -> if !started then Ended unconfirmed else Nothing_ran (Some Error.Guard_broken)

(* [work] is protected from the caller's cancellation, which is only one more
   reason to stop: Eio would otherwise kill the guard and leave the program. *)
let shielded t work =
  let stop = stop () in
  (* Until there is a verdict nothing is known. *)
  let verdict = ref (Ended unconfirmed) in
  let finished, finish = Promise.create () in
  (try
     Fiber.both
       (fun () -> Eio.Cancel.protect (fun () ->
          verdict := Fiber.any [
            (fun () -> work ~stop);
            (fun () -> Promise.await t.closing; stop.ask Closing; Fiber.await_cancel ())];
          Promise.resolve finish ()))
       (fun () -> try Promise.await finished with Eio.Cancel.Cancelled _ -> stop.ask Cancelled)
   with Eio.Cancel.Cancelled _ -> ());
  !verdict

let take counter cap = Atomic.fetch_and_add counter 1 < cap || (Atomic.decr counter; false)

let in_slots t (declared : P.declaration) work =
  let slots = List.assoc declared.name t.slots in
  if not (take slots.held declared.max_concurrent) then Nothing_ran (Some Error.Overloaded)
  else if not (take t.process_slots (Registry.max_concurrent t.registry)) then (
    Atomic.decr slots.held; Nothing_ran (Some Error.Overloaded))
  else begin
    let verdict = work () in
    (match verdict with
     | Ended { clean = None; _ } ->
         N.disable t.installation declared.name Error.Cleanup_unconfirmed;
         if Atomic.exchange slots.lost true then Atomic.decr t.process_slots
     | Ended { clean = Some _; _ } | Nothing_ran _ -> Atomic.decr slots.held; Atomic.decr t.process_slots);
    verdict
  end

let observe t (declared : P.declaration) { outcome; clean } =
  let outcome = match outcome with
    | Some (Ok _) -> "ok" | Some (Error error) -> Error.code error | None -> "cancelled" in
  Eio.Cancel.protect @@ fun () ->
  try t.on_end { program = declared.name; outcome; cleanup = clean } with _ -> Atomic.incr t.observer_failures

(* Counted from before the first look at the installation until the observer has
   its record, so that [close] waits for this run or this run sees it closing. *)
let counted t work =
  Atomic.incr t.running;
  Fun.protect work ~finally:(fun () -> Atomic.decr t.running; Eio.Condition.broadcast t.ended)

let run t scope invocation =
  let declared = P.invoked invocation in
  Fiber.check ();
  let* () = if Registry.registered t.registry declared then Ok () else Error Error.Program_unknown in
  let* verdict = counted t @@ fun () ->
    let t = { t with world = t.new_world () } in
    let* launch = admissible t scope declared in
    let* admitted = P.admit ~base_name:launch.base_name invocation in
    let verdict = in_slots t declared (fun () -> shielded t (guarded t scope launch admitted declared)) in
    (match verdict with Ended ended -> observe t declared ended | Nothing_ran _ -> ());
    Ok verdict in
  Fiber.check ();
  match verdict with
  | Nothing_ran (Some error) | Ended { outcome = Some (Error error); _ } -> Error error
  | Ended { outcome = Some (Ok result); _ } -> Ok result
  (* Both mean a cancelled caller, which the check above has raised for. *)
  | Nothing_ran None | Ended { outcome = None; _ } -> Error Error.Outcome_unknown

let close t =
  ignore (Promise.try_resolve t.close () : bool);
  Eio.Cancel.protect @@ fun () ->
  Eio.Condition.loop_no_mutex t.ended (fun () -> if Atomic.get t.running = 0 then Some () else None)

let with_runner env ~environment ~registry ~installation ?(on_end = ignore) ?world ?(process_slots = process_slots) use =
  let closing, close_promise = Promise.create () in
  let slots (P.Program program) =
    (P.declaration program).name, { held = Atomic.make 0; lost = Atomic.make false } in
  let default = { env; limiting = (fun _ clock -> clock); starting = (fun _ _ -> ()); refused = ignore } in
  let t = { world = default; new_world = Option.value world ~default:(fun () -> default); process_slots;
            environment; registry; installation; on_end; observer_failures = Atomic.make 0;
            slots = List.map slots (Registry.programs registry); closing; close = close_promise;
            running = Atomic.make 0; ended = Eio.Condition.create () } in
  Fun.protect ~finally:(fun () -> close t) (fun () -> use t)
