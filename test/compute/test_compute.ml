module C = Framework_compute
module B = Framework_compute_bootstrap

let ok = Result.get_ok
let reject expected actual = assert (actual = Error expected)
let integers = Option.get (B.integer ~min:0 ~max:16)
let job name compute = ok (B.job ~name ~input:integers ~output:integers compute)
let timeout env f = Eio.Time.with_timeout_exn (Eio.Stdenv.clock env) 10. f

let checks env =
  let domain_mgr = Eio.Stdenv.domain_mgr env in
  let ordinary = job "ordinary" Fun.id in
  let impostor = job "ordinary" Fun.id in
  let invalid = job "invalid" (fun _ -> -1) in
  let raising = job "raising" (fun _ -> failwith "worker-private-fixture-message") in
  let unrelated = job "unrelated" Fun.id in
  let kept = ref None in
  assert (B.integer ~min:1 ~max:0 = None);
  assert (B.bytes ~max_bytes:262145 = None);
  assert (B.job ~name:"../invalid" ~input:integers ~output:integers Fun.id = Error B.Invalid_name);
  let bytes = Option.get (B.bytes ~max_bytes:262144) in
  let short_bytes = Option.get (B.bytes ~max_bytes:2) in
  let length = ok (B.job ~name:"payload.length" ~input:bytes ~output:integers String.length) in
  let bytes_out = ok (B.job ~name:"payload.short" ~input:integers ~output:short_bytes
    (fun length -> String.make length 'x')) in
  reject B.Invalid_config (B.with_pool ~domain_mgr ~workers:0 ~max_waiting:0 [B.Job ordinary] (fun _ -> assert false));
  reject B.Invalid_registry (B.with_pool ~domain_mgr ~workers:1 ~max_waiting:0 [] (fun _ -> assert false));
  reject B.Invalid_registry (B.with_pool ~domain_mgr ~workers:1 ~max_waiting:0
    [B.Job ordinary; B.Job impostor] (fun _ -> assert false));
  let registry = List.init 33 (fun index -> B.Job (job ("task." ^ string_of_int index) Fun.id)) in
  reject B.Invalid_registry (B.with_pool ~domain_mgr ~workers:1 ~max_waiting:0
    registry (fun _ -> assert false));
  ok (B.with_pool ~domain_mgr ~workers:1 ~max_waiting:0
    [B.Job ordinary; B.Job invalid; B.Job raising; B.Job length; B.Job bytes_out]
    (fun pool ->
      kept := Some pool;
      reject C.Not_registered (C.run pool impostor 1);
      reject C.Not_registered (C.run pool unrelated 1);
      reject C.Invalid_input (C.run pool ordinary 17);
      reject C.Invalid_output (C.run pool invalid 1);
      reject C.Worker_failed (C.run pool raising 1);
      assert (C.run pool length "binary\000value" = Ok 12);
      reject C.Invalid_output (C.run pool length (String.make 262144 'x'));
      reject C.Invalid_input (C.run pool length (String.make 262145 'x'));
      assert (C.run pool bytes_out 2 = Ok "xx");
      reject C.Invalid_output (C.run pool bytes_out 3);
      let foreign = Eio.Domain_manager.run_raw domain_mgr (fun () -> C.run pool ordinary 2) in
      reject C.Closed foreign;
      assert (C.run pool ordinary 3 = Ok 3)));
  reject C.Closed (C.run (Option.get !kept) ordinary 1)

let controlled_overlap env =
  let release, open_gate = Eio.Promise.create () in
  let first, mark_first = Eio.Promise.create () and second, mark_second = Eio.Promise.create () in
  let ran_cancelled_waiter = Atomic.make false in
  let controlled = job "controlled" (function
    | 1 -> Eio.Promise.resolve mark_first (Domain.self ());
        Eio.Promise.await release; 1
    | 2 -> Eio.Promise.resolve mark_second (Domain.self ());
        Eio.Promise.await release; 2
    | 3 -> Atomic.set ran_cancelled_waiter true; 3
    | input -> input) in
  let domain_mgr = Eio.Stdenv.domain_mgr env in
  ok (B.with_pool ~domain_mgr ~workers:2 ~max_waiting:1 [B.Job controlled] (fun pool ->
    Eio.Switch.run @@ fun sw ->
    Fun.protect ~finally:(fun () -> ignore (Eio.Promise.try_resolve open_gate ())) @@ fun () ->
    timeout env @@ fun () ->
    let cancellable input =
      let context, record_context = Eio.Promise.create () in
      let caller = Eio.Fiber.fork_promise ~sw (fun () ->
        try Eio.Cancel.sub (fun cancel ->
          Eio.Promise.resolve record_context cancel;
          ignore (C.run pool controlled input);
          false)
        with Eio.Cancel.Cancelled Exit -> true) in
      caller, Eio.Promise.await context in
    let caller, cancel = cancellable 1 in
    let other = Eio.Fiber.fork_promise ~sw (fun () -> C.run pool controlled 2) in
    let left = Eio.Promise.await first in
    let right = Eio.Promise.await second in
    assert (left <> right && left <> Domain.self () && right <> Domain.self ());
    let queued, cancel_queued = cancellable 3 in
    reject C.Busy (C.run pool controlled 4);
    Eio.Cancel.cancel cancel Exit;
    Eio.Cancel.cancel cancel_queued Exit;
    assert (Eio.Promise.await_exn caller);
    assert (Eio.Promise.await_exn queued);
    reject C.Busy (C.run pool controlled 4);
    Eio.Promise.resolve open_gate ();
    assert (Eio.Promise.await_exn other = Ok 2);
    let rec replacement () = match C.run pool controlled 4 with
      | Error C.Busy -> Eio.Fiber.yield (); replacement ()
      | result -> assert (result = Ok 4) in
    replacement ();
    assert (not (Atomic.get ran_cancelled_waiter))));
  print_endline "Two distinct worker domains overlapped; cancellation retained both accepted reservations until dispatch completed."

let drain env =
  let started, start = Eio.Promise.create () and release, open_gate = Eio.Promise.create () in
  let settled = Atomic.make false in
  let wait = job "drain" (fun input ->
    Eio.Promise.resolve start ();
    Eio.Promise.await release;
    Atomic.set settled true;
    input) in
  let domain_mgr = Eio.Stdenv.domain_mgr env in
  Eio.Switch.run @@ fun sw ->
  Fun.protect ~finally:(fun () -> ignore (Eio.Promise.try_resolve open_gate ())) @@ fun () ->
  timeout env @@ fun () ->
  let context, store = Eio.Promise.create () in
  let outer = Eio.Fiber.fork_promise ~sw (fun () ->
    try Eio.Cancel.sub (fun cancel ->
      Eio.Promise.resolve store cancel;
      ignore (B.with_pool ~domain_mgr ~workers:1 ~max_waiting:0 [B.Job wait] (fun pool ->
        ignore (C.run pool wait 1)));
      false)
    with Eio.Cancel.Cancelled Exit -> true) in
  Eio.Promise.await started;
  Eio.Cancel.cancel (Eio.Promise.await context) Exit;
  Eio.Fiber.yield ();
  assert (not (Eio.Promise.is_resolved outer));
  assert (not (Atomic.get settled));
  Eio.Promise.resolve open_gate ();
  assert (Eio.Promise.await_exn outer);
  assert (Atomic.get settled)

let normal_close env =
  let started, start = Eio.Promise.create () and release, open_gate = Eio.Promise.create () in
  let leave, close = Eio.Promise.create () and exposed, expose = Eio.Promise.create () in
  let finished = Atomic.make 0 in
  let job = job "settle" (fun input ->
    if input = 1 then (Eio.Promise.resolve start (); Eio.Promise.await release);
    Atomic.incr finished;
    input) in
  let domain_mgr = Eio.Stdenv.domain_mgr env in
  Eio.Switch.run @@ fun sw ->
  Fun.protect ~finally:(fun () ->
    ignore (Eio.Promise.try_resolve close ());
    ignore (Eio.Promise.try_resolve open_gate ())) @@ fun () ->
  timeout env @@ fun () ->
  let scope = Eio.Fiber.fork_promise ~sw (fun () ->
    B.with_pool ~domain_mgr ~workers:1 ~max_waiting:1 [B.Job job] (fun pool ->
      Eio.Promise.resolve expose pool;
      Eio.Promise.await leave)) in
  let pool = Eio.Promise.await exposed in
  let running = Eio.Fiber.fork_promise ~sw (fun () -> C.run pool job 1) in
  Eio.Promise.await started;
  let submitted, submit = Eio.Promise.create () in
  let queued = Eio.Fiber.fork_promise ~sw (fun () ->
    Eio.Promise.resolve submit ();
    C.run pool job 2) in
  Eio.Promise.await submitted;
  reject C.Busy (C.run pool job 3);
  Eio.Promise.resolve close ();
  let rec closing () = match C.run pool job 3 with
    | Error C.Busy -> Eio.Fiber.yield (); closing ()
    | outcome -> reject C.Closed outcome in
  closing ();
  assert (not (Eio.Promise.is_resolved scope));
  assert (Atomic.get finished = 0);
  Eio.Promise.resolve open_gate ();
  assert (Eio.Promise.await_exn running = Ok 1);
  assert (Eio.Promise.await_exn queued = Ok 2);
  assert (Eio.Promise.await_exn scope = Ok ());
  assert (Atomic.get finished = 2)

let () = Eio_main.run @@ fun env ->
  checks env;
  controlled_overlap env;
  drain env;
  normal_close env;
  print_endline "Typed admission, cross-domain refusal, worker errors, close, and cancellation drain passed."
