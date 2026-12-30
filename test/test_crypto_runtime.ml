open Framework_crypto
module Bootstrap = Framework_crypto_bootstrap
module Internal = Framework_crypto_internal
module Worker = Internal.Worker
module Fault_worker = Test_crypto_fault_worker

let get = function Ok value -> value | Error error -> Alcotest.fail (Error.code error)
let expect_error expected = function
  | Error actual -> Alcotest.(check string) "error code" (Error.code expected) (Error.code actual)
  | Ok _ -> Alcotest.fail "expected provider failure"

let resolve = Eio.Promise.resolve
let await = Eio.Promise.await
let promise () = Eio.Promise.create ()
let run worker fn = Worker.run worker fn ~dispose:ignore
let get_worker = Internal.Runtime.worker
let release resolver = ignore (Eio.Promise.try_resolve resolver ())
module Purpose = Purpose (struct let name = "runtime.test" end) ()

let on_loop f () = Eio_main.run @@ fun env -> f (Eio.Stdenv.domain_mgr env) env
let with_runtime ?admission ?workers ?max_waiting mgr fn =
  let use runtime = fn runtime; Ok () in
  get (match admission with
    | None -> Bootstrap.with_runtime ~domain_mgr:mgr ?workers ?max_waiting use
    | Some admission -> Bootstrap.with_shared_runtime ~domain_mgr:mgr ~admission ?workers ?max_waiting use)

let invalid_bounds = on_loop @@ fun mgr _ ->
  List.iter (fun (workers, max_waiting) ->
    expect_error Error.Invalid_input
      (Bootstrap.with_runtime ~domain_mgr:mgr ~workers ~max_waiting (fun _ ->
        Alcotest.fail "invalid configuration started a runtime")))
    [0, 0; 5, 0; 1, -1; 1, 65];
  with_runtime ~workers:4 ~max_waiting:64 mgr ignore

let admission_bounds () =
  List.iter (fun (workers, max_waiting) ->
    expect_error Error.Invalid_input (Bootstrap.Admission.create ~workers ~max_waiting))
    [0, 0; 5, 0; 1, -1; 1, 65; max_int, max_int];
  ignore (get (Bootstrap.Admission.create ~workers:4 ~max_waiting:64))

let expired_and_cross_domain = on_loop @@ fun mgr _ ->
  let runtime = get (Bootstrap.with_runtime ~domain_mgr:mgr (fun runtime ->
    let result = Eio.Domain_manager.run mgr (fun () -> Token.create runtime Purpose.value) in
    expect_error Error.Closed result;
    Ok runtime)) in
  expect_error Error.Closed (Token.create runtime Purpose.value)

let queued_and_busy = on_loop @@ fun mgr _ ->
  with_runtime ~workers:1 ~max_waiting:1 mgr @@ fun runtime ->
  let worker = get_worker runtime in
  let started, start = promise () in
  let unblock, unblocking = promise () in
  let queued, queue = promise () in
  Eio.Switch.run @@ fun sw ->
  Fun.protect ~finally:(fun () -> release unblocking) @@ fun () ->
  let occupying = Eio.Fiber.fork_promise ~sw (fun () ->
    run worker (fun () -> resolve start (); await unblock; 1)) in
  await started;
  let waiting = Eio.Fiber.fork_promise ~sw (fun () ->
    resolve queue ();
    run worker (fun () -> 2)) in
  await queued;
  expect_error Error.Busy (run worker (fun () -> 3));
  release unblocking;
  Alcotest.(check int) "running result" 1 (get (Eio.Promise.await_exn occupying));
  Alcotest.(check int) "queued result" 2 (get (Eio.Promise.await_exn waiting))

let start_cancellable ~sw fn =
  let ready, ready_u = promise () in
  let fiber = Eio.Fiber.fork_promise ~sw (fun () ->
    try
      Eio.Cancel.sub (fun cc -> resolve ready_u cc; fn ());
      false
    with Eio.Cancel.Cancelled Exit -> true) in
  (await ready, fiber)

let cancelled_running = on_loop @@ fun mgr _ ->
  with_runtime ~workers:1 ~max_waiting:0 mgr @@ fun runtime ->
  let worker = get_worker runtime in
  let started, start = promise () in
  let unblock, unblocking = promise () in
  let disposed = ref 0 in
  let close_disposable, closed = promise () in
  Eio.Switch.run @@ fun sw ->
  Fun.protect ~finally:(fun () -> release unblocking) @@ fun () ->
  let cc, caller = start_cancellable ~sw (fun () ->
    ignore (Worker.run worker (fun () -> resolve start (); await unblock; 4)
      ~dispose:(fun result ->
        Alcotest.(check int) "disposed result" 4 result;
        incr disposed;
        resolve closed ()))) in
  await started;
  Eio.Cancel.cancel cc Exit;
  Alcotest.(check bool) "caller cancelled" true (Eio.Promise.await_exn caller);
  expect_error Error.Busy (run worker (fun () -> ()));
  release unblocking;
  await close_disposable;
  ignore (get (run worker (fun () -> ())));
  Alcotest.(check int) "disposed exactly once" 1 !disposed

let cancelled_queued = on_loop @@ fun mgr _ ->
  with_runtime ~workers:1 ~max_waiting:2 mgr @@ fun runtime ->
  let worker = get_worker runtime in
  let started, start = promise () in
  let unblock, unblocking = promise () in
  let ran = Atomic.make false in
  Eio.Switch.run @@ fun sw ->
  Fun.protect ~finally:(fun () -> release unblocking) @@ fun () ->
  let occupying = Eio.Fiber.fork_promise ~sw (fun () ->
    run worker (fun () -> resolve start (); await unblock)) in
  await started;
  let cc, caller = start_cancellable ~sw (fun () ->
    ignore (run worker (fun () -> Atomic.set ran true))) in
  Eio.Cancel.cancel cc Exit;
  Alcotest.(check bool) "queued caller cancelled" true (Eio.Promise.await_exn caller);
  release unblocking;
  ignore (get (Eio.Promise.await_exn occupying));
  ignore (get (run worker (fun () -> ())));
  Alcotest.(check bool) "abandoned queued work skipped" false (Atomic.get ran)

let completion_race = on_loop @@ fun mgr env ->
  let totals = List.init 20 (fun _ -> ref 0) in
  with_runtime ~workers:1 ~max_waiting:1 mgr (fun runtime ->
    let worker = get_worker runtime in
    List.iter (fun owned ->
      let started, start = promise () in
      let unblock, unblocking = promise () in
      let settled, settle = promise () in
      Eio.Switch.run (fun sw ->
        Fun.protect ~finally:(fun () -> release unblocking) @@ fun () ->
        let take value =
          owned := !owned + value;
          release settle in
        let cc, caller = start_cancellable ~sw (fun () ->
          take (get (Worker.run worker (fun () -> resolve start (); await unblock; 1) ~dispose:take))) in
        await started;
        release unblocking;
        Eio.Fiber.yield ();
        Eio.Cancel.cancel cc Exit;
        ignore (Eio.Promise.await_exn caller);
        (* The executor can run a later job before this service fiber disposes
           its abandoned result. Wait for ownership itself to settle. *)
        try Eio.Time.with_timeout_exn (Eio.Stdenv.clock env) 4.0 (fun () -> await settled)
        with Eio.Time.Timeout -> Alcotest.fail "completion ownership did not settle")) totals);
  (* Shutdown has drained the service fibers, including any late disposal. *)
  List.iter (fun owned ->
    Alcotest.(check int) "ownership transferred or disposed once" 1 !owned) totals

(* Keep both a waiting caller and an abandoned result in flight. The peer has
   its own local capacity and must observe both global reservations. *)
let shared_lifecycle = on_loop @@ fun mgr env ->
  let admission = get (Bootstrap.Admission.create ~workers:1 ~max_waiting:1) in
  with_runtime ~admission ~workers:1 ~max_waiting:0 mgr @@ fun first ->
  with_runtime ~admission mgr @@ fun peer ->
  let occupied, occupy = promise () and unblock, unblocking = promise () in
  let disposed, dispose = promise () in
  let first_worker = get_worker first and peer_worker = get_worker peer in
  let ran = Atomic.make false in
  Eio.Time.with_timeout_exn (Eio.Stdenv.clock env) 5. @@ fun () ->
  Eio.Switch.run @@ fun sw ->
  Fun.protect ~finally:(fun () -> release unblocking) @@ fun () ->
  let running_cc, running = start_cancellable ~sw (fun () ->
    ignore (Worker.run first_worker (fun () -> resolve occupy (); await unblock)
      ~dispose:(fun () ->
        resolve dispose ()))) in
  await occupied;
  Eio.Domain_manager.run mgr (fun () ->
    if Token.create peer Purpose.value <> Error Error.Closed then failwith "foreign access used remaining admission");
  expect_error Error.Busy (Token.create first Purpose.value);
  let queued_cc, queued = start_cancellable ~sw (fun () ->
    ignore (run peer_worker (fun () -> Atomic.set ran true))) in
  expect_error Error.Busy (Token.create peer Purpose.value);
  Eio.Domain_manager.run mgr (fun () ->
    if Token.create peer Purpose.value <> Error Error.Closed then failwith "foreign access");
  Eio.Cancel.cancel queued_cc Exit;
  Eio.Cancel.cancel running_cc Exit;
  Alcotest.(check bool) "queued caller cancelled" true (Eio.Promise.await_exn queued);
  Alcotest.(check bool) "running caller cancelled" true (Eio.Promise.await_exn running);
  Alcotest.(check bool) "running job still owns its result" false (Eio.Promise.is_resolved disposed);
  release unblocking;
  await disposed;
  let rec after_drain () =
    match Token.create peer Purpose.value with
    | Error Busy -> Eio.Fiber.yield (); after_drain ()
    | result -> ignore (get result) in
  after_drain ();
  Alcotest.(check bool) "cancelled queued job skipped" false (Atomic.get ran)

let shared_disposal = on_loop @@ fun mgr env ->
  let admission = get (Bootstrap.Admission.create ~workers:1 ~max_waiting:0) in
  with_runtime ~admission mgr @@ fun peer ->
  let occupied, occupy = promise () and unblock, unblocking = promise () in
  let draining, drain = promise () in
  let disposals = ref 0 in
  Eio.Time.with_timeout_exn (Eio.Stdenv.clock env) 5. @@ fun () ->
  Eio.Switch.run @@ fun outer ->
  Fun.protect ~finally:(fun () -> release unblocking) @@ fun () ->
  let owner = Eio.Fiber.fork_promise ~sw:outer (fun () ->
    with_runtime ~admission mgr @@ fun first ->
    let context = Internal.Runtime.context first in
    let cc, caller = start_cancellable ~sw:outer (fun () ->
      ignore (Worker.run (get_worker first) (fun () ->
        let secret = Option.get (Internal.Native.token_create context) in
        resolve occupy ();
        await unblock;
        secret)
        ~dispose:(fun secret ->
          Fun.protect ~finally:(fun () -> Internal.Native.destroy_secret secret) @@ fun () ->
          incr disposals;
          if not (Internal.Native.owns_secret context secret) then failwith "context closed before disposal";
          if Token.create peer Purpose.value <> Error Error.Busy then failwith "admission released before disposal"))) in
    await occupied;
    Eio.Cancel.cancel cc Exit;
    if not (Eio.Promise.await_exn caller) then failwith "caller escaped cancellation";
    resolve drain ()) in
  await draining;
  Alcotest.(check bool) "first runtime is still draining" false (Eio.Promise.is_resolved owner);
  expect_error Error.Busy (Token.create peer Purpose.value);
  release unblocking;
  Eio.Promise.await_exn owner;
  Alcotest.(check int) "one disposal with live context" 1 !disposals;
  ignore (get (Token.create peer Purpose.value))

let fault_recovery admission fault = on_loop @@ fun mgr _ ->
  with_runtime ~workers:1 ~max_waiting:0 mgr @@ fun runtime ->
  let context = Internal.Runtime.context runtime in
  get (Fault_worker.with_pool ?admission ~domain_mgr:mgr ~workers:1 ~max_waiting:0 (fun worker ->
  let disposals = ref 0 in
  let created = Atomic.make false in
  let slots_during_disposal = ref None in
  let result =
    try Fault_worker.fail_at fault worker
      (fun () ->
        match Internal.Native.token_create context with
        | None -> failwith "native setup failed"
        | Some secret -> Atomic.set created true; secret)
      ~dispose:(fun secret ->
        slots_during_disposal := Option.map Fault_worker.idle_slots admission;
        Internal.Native.destroy_secret secret;
        incr disposals)
    with Out_of_memory -> Error Error.Crypto_failure in
  expect_error Error.Crypto_failure result;
  let executed = fault <> Fault_worker.Before_fork in
  if executed && Option.is_some admission then
    Alcotest.(check (option (pair int int))) "reservation and execution permit held during disposal"
      (Some (1, 0)) !slots_during_disposal;
  Alcotest.(check bool) "native job execution" executed (Atomic.get created);
  Alcotest.(check int) "prior result disposed before replacement" (Bool.to_int executed) !disposals;
  ignore (get (Fault_worker.run worker (fun () -> ()) ~dispose:ignore));
  Alcotest.(check int) "disposed exactly once" (Bool.to_int executed) !disposals;
  Ok ()))

let dispatch_failure_before_entry admission = on_loop @@ fun mgr _ ->
  get (Fault_worker.with_pool ?admission ~domain_mgr:mgr ~workers:1 ~max_waiting:0 (fun worker ->
    expect_error Error.Crypto_failure
      (Fault_worker.fail_before_dispatch worker
        (fun () -> Alcotest.fail "undispatched job ran") ~dispose:ignore);
    ignore (get (Fault_worker.run worker (fun () -> ()) ~dispose:ignore));
    Ok ()))

let wait_registration_failure admission ~fail_response = on_loop @@ fun mgr env ->
  with_runtime ~workers:1 ~max_waiting:0 mgr @@ fun runtime ->
  let context = Internal.Runtime.context runtime in
  get (Fault_worker.with_pool ?admission ~domain_mgr:mgr ~workers:1 ~max_waiting:0 (fun worker ->
    let entered, enter = promise () in
    let injecting, inject = promise () in
    let unblock, unblocking = promise () in
    let disposed, dispose = promise () in
    let disposals = ref 0 in
    Eio.Switch.run (fun sw ->
      Fun.protect ~finally:(fun () -> release unblocking) @@ fun () ->
      let timeout fn = Eio.Time.with_timeout_exn (Eio.Stdenv.clock env) 2.0 fn in
      let before_failure_response () =
        resolve inject ();
        if fail_response then raise Out_of_memory
      in
      let request = Eio.Fiber.fork_promise ~sw (fun () ->
        Fault_worker.fail_wait_registration ~before_failure_response (fun () -> await entered) worker
          (fun () ->
            match Internal.Native.token_create context with
            | None -> failwith "native token creation failed"
            | Some secret -> resolve enter (); await unblock; secret)
          ~dispose:(fun secret ->
            Internal.Native.destroy_secret secret;
            incr disposals;
            resolve dispose ())) in
      timeout (fun () -> await injecting);
      if not fail_response then
        expect_error Error.Crypto_failure (timeout (fun () -> Eio.Promise.await_exn request));
      expect_error Error.Busy (Fault_worker.run worker (fun () -> ()) ~dispose:ignore);
      Alcotest.(check int) "disposal waits for executing worker" 0 !disposals;
      release unblocking;
      timeout (fun () -> await disposed);
      expect_error Error.Crypto_failure (timeout (fun () -> Eio.Promise.await_exn request));
      ignore (get (Fault_worker.run worker (fun () -> ()) ~dispose:ignore)));
    Alcotest.(check int) "running result disposed exactly once" 1 !disposals;
    Ok ()))

let aborted_dispatch_cannot_start admission = on_loop @@ fun mgr _ ->
  let executed = Atomic.make false in
  get (Fault_worker.with_pool ?admission ~domain_mgr:mgr ~workers:1 ~max_waiting:1 (fun worker ->
    let occupied, occupy = promise () in
    let unblock, unblocking = promise () in
    Eio.Switch.run (fun sw ->
      Fun.protect ~finally:(fun () -> release unblocking) @@ fun () ->
      let active = Eio.Fiber.fork_promise ~sw (fun () ->
        Fault_worker.run worker (fun () -> resolve occupy (); await unblock) ~dispose:ignore) in
      await occupied;
      expect_error Error.Crypto_failure
        (Fault_worker.fail_wait_registration ignore worker
          (fun () -> Atomic.set executed true) ~dispose:ignore);
      release unblocking;
      ignore (get (Eio.Promise.await_exn active));
      ignore (get (Fault_worker.run worker (fun () -> ()) ~dispose:ignore)));
    Ok ()));
  Alcotest.(check bool) "revoked callback cannot execute" false (Atomic.get executed)

let token_wrapping_failure = on_loop @@ fun mgr _ ->
  with_runtime ~workers:1 ~max_waiting:0 mgr @@ fun runtime ->
  let worker = get_worker runtime in
  let context = Internal.Runtime.context runtime in
  let dispose = Option.iter Internal.Native.destroy_secret in
  let secret = match get (Worker.run worker
    (fun () -> Internal.Native.token_create context) ~dispose) with
    | Some secret -> secret
    | None -> Alcotest.fail "native token creation failed" in
  Fun.protect ~finally:(fun () -> Internal.Native.destroy_secret secret) @@ fun () ->
  let captured = Some secret in
  let failed = try
    ignore (Test_crypto_fault_token.own_result (fun _ -> raise Out_of_memory) captured);
    false
  with Out_of_memory -> true in
  Alcotest.(check bool) "wrapper allocation failed" true failed;
  Alcotest.(check bool) "native token disposed on wrapper failure" false
    (Internal.Native.owns_secret context secret)

let parent_cancel_drains = on_loop @@ fun mgr _ ->
  let started, start = promise () in
  let unblock, unblocking = promise () in
  let stopping, stop = promise () in
  let returned, return = promise () in
  let disposed = ref false in
  Eio.Switch.run @@ fun outer ->
  Fun.protect ~finally:(fun () -> release unblocking) @@ fun () ->
  let cc, caller = start_cancellable ~sw:outer (fun () ->
    Fun.protect ~finally:(fun () -> resolve return ()) @@ fun () ->
    Eio.Switch.run @@ fun parent ->
    with_runtime mgr @@ fun runtime ->
    let worker = get_worker runtime in
    Eio.Fiber.fork ~sw:parent (fun () ->
      ignore (Worker.run worker (fun () -> resolve start (); await unblock)
        ~dispose:(fun () -> disposed := true)));
    Fun.protect ~finally:(fun () -> resolve stop worker) Eio.Fiber.await_cancel) in
  await started;
  Eio.Cancel.cancel cc Exit;
  let worker = await stopping in
  let rec wait_closed () =
    match Worker.check worker with
    | Error Closed -> ()
    | Ok () -> Eio.Fiber.yield (); wait_closed ()
    | Error other -> Alcotest.fail (Error.code other) in
  wait_closed ();
  Alcotest.(check bool) "runtime scope still draining" false (Eio.Promise.is_resolved returned);
  release unblocking;
  Alcotest.(check bool) "parent cancellation propagated" true (Eio.Promise.await_exn caller);
  Alcotest.(check bool) "result disposed before returning" true !disposed

let parent_cancel_stops_admission = on_loop @@ fun mgr _ ->
  let ready, enter = promise () in
  let unblock, unblocking = promise () in
  Eio.Switch.run @@ fun sw ->
  Fun.protect ~finally:(fun () -> release unblocking) @@ fun () ->
  let cc, caller = start_cancellable ~sw (fun () ->
    with_runtime mgr @@ fun runtime ->
    Eio.Cancel.protect (fun () ->
      resolve enter ();
      await unblock;
      expect_error Error.Closed (Token.create runtime Purpose.value));
    Eio.Fiber.check ()) in
  await ready;
  Eio.Cancel.cancel cc Exit;
  release unblocking;
  Alcotest.(check bool) "parent cancellation propagated" true (Eio.Promise.await_exn caller)

module Gated_domain_manager = struct
  type t = {
    underlying : Eio.Domain_manager.ty Eio.Domain_manager.t;
    entered : unit Eio.Promise.u;
    unblock : unit Eio.Promise.t;
  }

  let run t fn = Eio.Domain_manager.run t.underlying (fun () ->
    resolve t.entered ();
    await t.unblock;
    let cancelled, _ = promise () in
    fn ~cancelled)

  let run_raw t fn = Eio.Domain_manager.run_raw t.underlying fn
end

let cancels_before_ready = on_loop @@ fun mgr _ ->
  let started, entered = promise () in
  let unblock, unblocking = promise () in
  let domain_mgr = Eio.Resource.T (
    { Gated_domain_manager.underlying = mgr; entered; unblock },
    Eio.Domain_manager.Pi.mgr (module Gated_domain_manager)) in
  Eio.Switch.run @@ fun sw ->
  Fun.protect ~finally:(fun () -> release unblocking) @@ fun () ->
  let cc, caller = start_cancellable ~sw (fun () ->
    with_runtime domain_mgr (fun _ -> Alcotest.fail "cancelled caller entered runtime")) in
  await started;
  Eio.Cancel.cancel cc Exit;
  release unblocking;
  Alcotest.(check bool) "startup cancellation drained" true (Eio.Promise.await_exn caller);
  with_runtime mgr ignore

type gate

external create_gate : unit -> gate = "framework_crypto_test_gate_create"
external gate_active : gate -> bool = "framework_crypto_test_gate_active" [@@noalloc]
external release_gate : gate -> unit = "framework_crypto_test_gate_release" [@@noalloc]

external gated_digest : gate -> Internal.Native.context -> Internal.Native.secret -> bool
  = "framework_crypto_test_digest"

let queued_shutdown_and_io = on_loop @@ fun mgr env ->
  let gate = create_gate () in
  let queued, queue = promise () in
  let stopped, stop = promise () in
  Eio.Switch.run @@ fun sw ->
  Fun.protect ~finally:(fun () -> release_gate gate) @@ fun () ->
  let runtime_owner = Eio.Fiber.fork_promise ~sw (fun () ->
    with_runtime ~workers:1 mgr @@ fun runtime ->
    let worker = get_worker runtime in
    let context = Internal.Runtime.context runtime in
    let token = get (Token.create runtime Purpose.value) in
    let owner = Domain.self () in
    Eio.Fiber.fork ~sw (fun () -> get (run worker (fun () ->
      if Domain.self () = owner then failwith "Native job ran on the owner domain";
      match Internal.Native.token_create context with
      | None -> failwith "Native token creation failed"
      | Some secret ->
        Fun.protect ~finally:(fun () -> Internal.Native.destroy_secret secret) @@ fun () ->
        if not (gated_digest gate context secret) then failwith "Native digest checkpoint failed")));
    Eio.Time.with_timeout_exn (Eio.Stdenv.clock env) 2.0 (fun () ->
      while not (gate_active gate) do Eio.Fiber.yield () done);
    Eio.Fiber.fork ~sw (fun () ->
      resolve queue ();
      ignore (get (Token.digest runtime token)));
    await queued;
    resolve stop worker) in
  let worker = Eio.Time.with_timeout_exn (Eio.Stdenv.clock env) 3.0 (fun () -> await stopped) in
  expect_error Error.Closed (run worker (fun () -> ()));
  Alcotest.(check bool) "shutdown still pending" false (Eio.Promise.is_resolved runtime_owner);
  Alcotest.(check bool) "EVP digest active before I/O" true (gate_active gate);
  let input, output = Eio_unix.pipe sw in
  Eio.Flow.copy_string "io" output;
  let data = Cstruct.create 2 in
  Eio.Flow.read_exact input data;
  Alcotest.(check string) "owner I/O during native digest" "io" (Cstruct.to_string data);
  Alcotest.(check bool) "EVP digest still active after I/O" true (gate_active gate);
  release_gate gate;
  Eio.Promise.await_exn runtime_owner

let fault_job worker fn = Fault_worker.run worker fn ~dispose:ignore

let with_contended_permit mgr env test =
  let admission = get (Fault_worker.Admission.create ~workers:1 ~max_waiting:2) in
  let with_worker f = get (Fault_worker.with_pool ~domain_mgr:mgr ~admission
    ~workers:1 ~max_waiting:2 (fun worker -> Ok (f worker))) in
  with_worker @@ fun first ->
  with_worker @@ fun peer ->
  let occupied, occupy = promise () and unblock, unblocking = promise () in
  Eio.Time.with_timeout_exn (Eio.Stdenv.clock env) 4. @@ fun () ->
  Eio.Switch.run @@ fun sw ->
  let release_holder () = release unblocking in
  Fun.protect ~finally:(fun () ->
    release_holder (); Fault_worker.notify_for_test_teardown admission) @@ fun () ->
  let holder = Eio.Fiber.fork_promise ~sw (fun () ->
    fault_job first (fun () -> resolve occupy (); await unblock)) in
  await occupied;
  test ~sw ~admission ~holder ~release_holder peer

let failed_permit_wait stage = on_loop @@ fun mgr env ->
  with_contended_permit mgr env @@ fun ~sw:_ ~admission ~holder ~release_holder peer ->
  let entries = Atomic.make 0 in
  Test_crypto_fault_scheduler.arm stage;
  expect_error Error.Crypto_failure (fault_job peer (fun () -> Atomic.incr entries));
  Alcotest.(check (pair int int)) "contended holder retains the sole permit" (1, 0)
    (Fault_worker.idle_slots admission);
  release_holder ();
  get (Eio.Promise.await_exn holder);
  Alcotest.(check (pair int int)) "failed registration cannot strand a permit" (0, 1)
    (Fault_worker.idle_slots admission);
  ignore (get (fault_job peer (fun () -> ())));
  Alcotest.(check int) "failed waiter never entered its callback" 0 (Atomic.get entries);
  Alcotest.(check (pair int int)) "peer completed with balanced capacity" (0, 1)
    (Fault_worker.idle_slots admission)

let failed_permit_handover = on_loop @@ fun mgr env ->
  with_contended_permit mgr env @@ fun ~sw ~admission ~holder ~release_holder peer ->
  let entries = Atomic.make 0 in
  Test_crypto_fault_scheduler.arm_claim ();
  let failed = Eio.Fiber.fork_promise ~sw (fun () ->
    fault_job peer (fun () -> Atomic.incr entries)) in
  let healthy = Eio.Fiber.fork_promise ~sw (fun () -> get (fault_job peer (fun () -> 7))) in
  Alcotest.(check (pair int int)) "all three admitted with one active" (3, 0)
    (Fault_worker.idle_slots admission);
  Test_crypto_fault_scheduler.arm_wake ();
  release_holder ();
  let notification_error = match Eio.Promise.await_exn holder with
    | exception Out_of_memory -> true
    | _ -> false in
  Alcotest.(check bool) "notification allocation failure reaches owner" true notification_error;
  expect_error Error.Crypto_failure (Eio.Promise.await_exn failed);
  Alcotest.(check int) "already-parked peer completes" 7 (Eio.Promise.await_exn healthy);
  Alcotest.(check int) "failed post-CAS claim never entered its callback" 0 (Atomic.get entries);
  Alcotest.(check (pair int int)) "failed post-CAS handoff restored exactly one permit" (0, 1)
    (Fault_worker.idle_slots admission)

let notification_result_ownership = on_loop @@ fun mgr env ->
  with_runtime mgr @@ fun runtime ->
  let context = Internal.Runtime.context runtime in
  let admission = get (Fault_worker.Admission.create ~workers:1 ~max_waiting:1) in
  let with_worker f = get (Fault_worker.with_pool ~domain_mgr:mgr ~admission
    ~workers:1 ~max_waiting:1 (fun worker -> Ok (f worker))) in
  let created = Atomic.make None and destroyed = Atomic.make false in
  let disposals = ref 0 and at_disposal = ref None and after_wake = ref None in
  let occupied, occupy = promise () and submitted, submit = promise () in
  let unblock, unblocking = promise () in
  let cleanup () = Option.iter (fun secret ->
    if Internal.Native.owns_secret context secret then Internal.Native.destroy_secret secret)
    (Atomic.get created) in
  Fun.protect ~finally:cleanup @@ fun () ->
  Eio.Time.with_timeout_exn (Eio.Stdenv.clock env) 4. @@ fun () ->
  Eio.Switch.run @@ fun sw ->
  let peer = Eio.Fiber.fork_promise ~sw (fun () -> Eio.Domain_manager.run mgr (fun () ->
    with_worker @@ fun worker ->
    await occupied;
    Eio.Switch.run @@ fun local ->
    let job = Eio.Fiber.fork_promise ~sw:local (fun () ->
      get (fault_job worker (fun () -> Atomic.get destroyed))) in
    resolve submit ();
    Eio.Promise.await_exn job)) in
  with_worker (fun worker ->
    Eio.Switch.run @@ fun local ->
    Fun.protect ~finally:(fun () -> release unblocking) @@ fun () ->
    let make_secret () =
      let secret = Internal.Native.token_create context in
      Atomic.set created secret;
      resolve occupy ();
      await unblock;
      Option.get secret in
    let dispose secret =
      incr disposals;
      at_disposal := Some (Fault_worker.idle_slots admission);
      Internal.Native.destroy_secret secret;
      Atomic.set destroyed true in
    let holder = Eio.Fiber.fork_promise ~sw:local (fun () ->
      Fault_worker.run worker make_secret ~dispose) in
    await submitted;
    Test_crypto_fault_scheduler.arm_after_wake (fun () ->
      after_wake := Some (Fault_worker.idle_slots admission));
    release unblocking;
    let failed = match Eio.Promise.await_exn holder with
      | exception Out_of_memory -> true
      | Ok secret -> Internal.Native.destroy_secret secret; false
      | Error _ -> false in
    Alcotest.(check bool) "notification failure reached owner" true failed);
  Alcotest.(check bool) "awakened remote peer executes only after disposal" true
    (Eio.Promise.await_exn peer);
  Alcotest.(check int) "undelivered native result disposed exactly once" 1 !disposals;
  List.iter (fun balance -> Alcotest.(check (option (pair int int)))
    "both reservations and sole permit retained" (Some (2, 0)) balance) [!after_wake; !at_disposal];
  Alcotest.(check bool) "native result destroyed" false
    (Internal.Native.owns_secret context (Option.get (Atomic.get created)));
  Alcotest.(check (pair int int)) "capacity restored" (0, 1) (Fault_worker.idle_slots admission);
  with_worker (fun worker ->
    get (fault_job worker (fun () -> ()));
    get (fault_job worker (fun () -> ())))

let shared_faults () =
  let admission = get (Fault_worker.Admission.create ~workers:1 ~max_waiting:0) in
  let check_idle workers admission =
    Alcotest.(check (pair int int)) "admission balanced after fault" (0, workers)
      (Fault_worker.idle_slots admission) in
  let shared = Some admission in
  List.iter (fun run -> run (); check_idle 1 admission) [
    fault_recovery shared Fault_worker.Before_fork;
    fault_recovery shared After_execute;
    fault_recovery shared Before_delivery;
    dispatch_failure_before_entry shared;
    wait_registration_failure shared ~fail_response:false;
    wait_registration_failure shared ~fail_response:true;
  ];
  (* Both callbacks reach the local executor so that one can be revoked there. *)
  let admission = get (Fault_worker.Admission.create ~workers:2 ~max_waiting:0) in
  aborted_dispatch_cannot_start (Some admission) ();
  check_idle 2 admission

let () = Alcotest.run "Crypto runtime" [
  "shared", [
    Alcotest.test_case "bootstrap bounds" `Quick admission_bounds;
    Alcotest.test_case "local limits, foreign refusal, waiting and running cancellation" `Quick shared_lifecycle;
    Alcotest.test_case "draining native context owns admission through disposal" `Quick shared_disposal;
    Alcotest.test_case "permit wait allocation before registration" `Quick
      (failed_permit_wait Test_crypto_fault_scheduler.Before_registration);
    Alcotest.test_case "permit wait allocation after registration" `Quick
      (failed_permit_wait Test_crypto_fault_scheduler.After_registration);
    Alcotest.test_case "failed notification and post-CAS cleanup wake a healthy peer" `Quick failed_permit_handover;
    Alcotest.test_case "notification failure owns native result through disposal" `Quick notification_result_ownership;
    Alcotest.test_case "release after injected faults" `Quick shared_faults;
  ];
  "lifecycle", [
    Alcotest.test_case "invalid and maximum bounds" `Quick invalid_bounds;
    Alcotest.test_case "expired and cross-domain" `Quick expired_and_cross_domain;
    Alcotest.test_case "parent switch cancellation drains" `Quick parent_cancel_drains;
    Alcotest.test_case "parent cancellation stops admission" `Quick parent_cancel_stops_admission;
    Alcotest.test_case "cancellation before startup" `Quick cancels_before_ready;
    Alcotest.test_case "pending shutdown and I/O" `Quick queued_shutdown_and_io;
  ];
  "workers", [
    Alcotest.test_case "bounded queue" `Quick queued_and_busy;
    Alcotest.test_case "zero-wait running cancellation" `Quick cancelled_running;
    Alcotest.test_case "cancelled queued work" `Quick cancelled_queued;
    Alcotest.test_case "completion ownership race" `Quick completion_race;
    Alcotest.test_case "allocation failure before fork" `Quick (fault_recovery None Fault_worker.Before_fork);
    Alcotest.test_case "allocation failure after execution" `Quick (fault_recovery None Fault_worker.After_execute);
    Alcotest.test_case "allocation failure during publication" `Quick (fault_recovery None Fault_worker.Before_delivery);
    Alcotest.test_case "allocation failure wrapping the token" `Quick token_wrapping_failure;
    Alcotest.test_case "allocation failure before dispatch" `Quick (dispatch_failure_before_entry None);
    Alcotest.test_case "wait registration failure after worker entry" `Quick
      (wait_registration_failure None ~fail_response:false);
    Alcotest.test_case "revoked callback cannot execute later" `Quick (aborted_dispatch_cannot_start None);
    Alcotest.test_case "failure reporting also raises during drain" `Quick
      (wait_registration_failure None ~fail_response:true);
  ];
]
