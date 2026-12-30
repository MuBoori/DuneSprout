module R = Framework_console_eio
let get = function Ok value -> value | Error _ -> failwith "invalid test setting"

let () = Eio_main.run @@ fun env ->
  let clock = Eio.Stdenv.mono_clock env in
  let grace = get (R.grace ~seconds:2.) in
  List.iter (fun seconds -> assert (Result.is_error (R.grace ~seconds)))
    [-0.1; 5.01; Float.nan; Float.infinity];
  let interrupt = ref 0 and terminate = ref 0 in
  let old_int = Sys.signal Sys.sigint (Sys.Signal_handle (fun _ -> incr interrupt)) in
  let old_term = Sys.signal Sys.sigterm (Sys.Signal_handle (fun _ -> incr terminate)) in
  Fun.protect ~finally:(fun () ->
    Sys.set_signal Sys.sigint old_int;
    Sys.set_signal Sys.sigterm old_term) @@ fun () ->
  let send signal = Unix.kill (Unix.getpid ()) signal in
  let assert_restored () =
    let previous = !interrupt, !terminate in
    send Sys.sigint; send Sys.sigterm;
    Eio.Fiber.yield ();
    assert ((!interrupt,!terminate) = (fst previous + 1, snd previous + 1)) in
  assert (R.run ~clock ~grace (fun ~sw:_ ~stop:_ -> 42) = Ok 42);
  assert_restored ();
  let marked = ref 0 in
  let active, enter = Eio.Promise.create () in
  let observed, observe = Eio.Promise.create () and done_, finish = Eio.Promise.create () in
  Eio.Fiber.both
    (fun () ->
      assert (R.run ~clock ~grace (fun ~sw ~stop ->
        Eio.Switch.on_release sw (fun () -> incr marked);
        Eio.Promise.resolve enter ();
        assert (Eio.Promise.await stop = R.Terminate);
        Eio.Promise.resolve observe ();
        Eio.Promise.await done_;
        assert (Eio.Promise.peek stop = Some R.Terminate)) = Error (R.Interrupted R.Terminate)))
    (fun () ->
      Eio.Promise.await active;
      let other = Eio.Domain_manager.run (Eio.Stdenv.domain_mgr env) (fun () ->
        R.run ~clock ~grace (fun ~sw:_ ~stop:_ -> assert false)) in
      assert (other = Error R.Busy);
      assert (R.run ~clock ~grace (fun ~sw:_ ~stop:_ -> assert false) = Error R.Busy);
      send Sys.sigterm;
      Eio.Promise.await observed;
      send Sys.sigint;
      Eio.Fiber.yield ();
      Eio.Promise.resolve finish ());
  assert (!marked = 1 && (!interrupt,!terminate) = (1,1));
  assert_restored ();
  assert (R.run ~clock ~grace (fun ~sw:_ ~stop:_ -> failwith "PRIVATE-RUNNER-FAILURE") = Error R.Failed);
  assert_restored ();
  let released = ref false in
  let context, context_ready = Eio.Promise.create () in
  Eio.Fiber.both
    (fun () ->
      match Eio.Cancel.sub (fun cancellation ->
        R.run ~clock ~grace (fun ~sw ~stop:_ ->
          Eio.Switch.on_release sw (fun () -> released := true);
          Eio.Promise.resolve context_ready cancellation;
          Eio.Fiber.await_cancel ())) with
      | exception Eio.Cancel.Cancelled Exit -> ()
      | _ -> assert false)
    (fun () -> Eio.Cancel.cancel (Eio.Promise.await context) Exit);
  assert !released;
  assert_restored ();
  let fatal = Fun.Finally_raised Out_of_memory in
  (match R.run ~clock ~grace (fun ~sw:_ ~stop:_ -> raise fatal) with
   | exception reported when reported == fatal -> ()
   | _ -> assert false);
  assert_restored ();
  let missing = Domain.spawn (fun () -> R.run ~clock ~grace (fun ~sw:_ ~stop:_ -> assert false)) in
  assert (Domain.join missing = Error R.Failed);
  assert_restored ()
