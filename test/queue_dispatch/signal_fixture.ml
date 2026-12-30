let () = Eio_main.run (fun _env ->
  let interrupts = ref 0 and terminations = ref 0 in
  let previous_int = Sys.signal Sys.sigint (Sys.Signal_handle (fun _ -> incr interrupts)) in
  let previous_term = Sys.signal Sys.sigterm (Sys.Signal_handle (fun _ -> incr terminations)) in
  Fun.protect ~finally:(fun () ->
    Sys.set_signal Sys.sigint previous_int; Sys.set_signal Sys.sigterm previous_term) (fun () ->
    Eio.Switch.run (fun sw ->
      let entered, enter = Eio.Promise.create () and outer_left, leave = Eio.Promise.create () in
      Queue_dispatch.with_signals (fun outer ->
        Eio.Fiber.fork ~sw (fun () -> Queue_dispatch.with_signals (fun inner ->
          if inner != outer then failwith "stop signal scope mismatch";
          Eio.Promise.resolve enter ();
          Eio.Promise.await outer_left;
          Unix.kill (Unix.getpid ()) Sys.sigterm;
          Eio.Promise.await inner;
          if !terminations <> 0 then failwith "process handler restored early"));
        Eio.Promise.await entered);
      Eio.Promise.resolve leave ());
    Unix.kill (Unix.getpid ()) Sys.sigint;
    Unix.kill (Unix.getpid ()) Sys.sigterm;
    Eio.Fiber.yield ();
    if !interrupts <> 1 || !terminations <> 1 then failwith "signal dispositions were not restored"))
