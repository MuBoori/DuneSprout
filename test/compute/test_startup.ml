module I = Compute_startup_fixture

let ok = Result.get_ok
let input = Option.get (I.integer ~min:0 ~max:1)
let job = ok (I.job ~name:"startup" ~input ~output:input Fun.id)

let cancelled_before_ready env =
  let domain_mgr = Eio.Stdenv.domain_mgr env and clock = Eio.Stdenv.clock env in
  let context, mark_context = Eio.Promise.create () in
  let before_ready, mark_before_ready = Eio.Promise.create () in
  Eio.Switch.run @@ fun sw ->
  let ready_seen = ref false in
  let startup = Eio.Fiber.fork_promise ~sw (fun () ->
    try Eio.Cancel.sub (fun cancel ->
      Eio.Promise.resolve mark_context cancel;
      let before_publish pool stopping =
        Eio.Promise.resolve mark_before_ready pool;
        (* Hold the service until the cancelled caller's finalizer closes its
           side, so [ready] cannot already be set when cancellation arrives. *)
        Eio.Promise.await stopping in
      ignore (I.with_pool_start ~before_publish ~domain_mgr ~workers:1 ~max_waiting:0
        [I.Job job] (fun _ -> ready_seen := true));
      false)
    with Eio.Cancel.Cancelled Exit -> true) in
  let pool = Eio.Time.with_timeout_exn clock 4. (fun () -> Eio.Promise.await before_ready) in
  Eio.Cancel.cancel (Eio.Promise.await context) Exit;
  match Eio.Time.with_timeout_exn clock 4. (fun () -> Eio.Promise.await_exn startup) with
  | cancelled -> assert cancelled; assert (not !ready_seen)
  | exception Eio.Time.Timeout ->
      (* Rescue the expected regression so the runner exits with a
         diagnostic even though shutdown deliberately outlives cancellation. *)
      pool.accepting <- false;
      Eio.Condition.broadcast pool.wake;
      ignore (Eio.Promise.await_exn startup);
      failwith "cancelled startup left the dispatcher accepting after stop"

exception Startup_failed

let failed_before_ready env =
  let domain_mgr = Eio.Stdenv.domain_mgr env and clock = Eio.Stdenv.clock env in
  let before_publish _ _ = raise Startup_failed in
  let entered = ref false in
  let failed = match Eio.Time.with_timeout_exn clock 4. (fun () ->
    I.with_pool_start ~before_publish ~domain_mgr ~workers:1 ~max_waiting:0
      [I.Job job] (fun _ -> entered := true)) with
    | exception Startup_failed -> true
    | _ -> false in
  assert (failed && not !entered)

let () = Eio_main.run @@ fun env ->
  cancelled_before_ready env;
  failed_before_ready env;
  print_endline "Cancellation and infrastructure failure before ready settle startup without admitting work."
