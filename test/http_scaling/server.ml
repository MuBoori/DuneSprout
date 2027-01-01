let () =
  let domains, keep_alive, maximum = match Array.to_list Sys.argv with
    | [_; domains; mode; maximum] ->
        let domains = int_of_string domains and maximum = int_of_string maximum in
        if not (List.mem domains [1; 2; 3; 4]) || maximum < 1 || maximum > 128 then
          invalid_arg "domains or maximum";
        let reuse = match mode with "reuse" -> true | "close" -> false | _ -> invalid_arg "mode" in
        domains, reuse, maximum
    | _ -> invalid_arg "server DOMAINS close|reuse MAX_CONNECTIONS" in
  let allocated = Array.make domains 0. in
  Eio_main.run (fun env ->
    let stop, resolver = Eio.Promise.create () in
    let previous = Sys.signal Sys.sigterm
      (Sys.Signal_handle (fun _ -> ignore (Eio.Promise.try_resolve resolver ()))) in
    Fun.protect ~finally:(fun () -> Sys.set_signal Sys.sigterm previous) (fun () ->
      Eio.Fiber.first
        (fun () -> Eio.Switch.run (fun sw ->
          let module B = Framework_http_bootstrap in
          let listener = Result.get_ok (B.validate ~clock:(Eio.Stdenv.mono_clock env)
              ~port:0 ~request_timeout:15. ~max_header_bytes:16384 ~max_connections:maximum ~keep_alive ()) in
          Result.get_ok (B.run_workers_validated ~sw ~env ~domains:(Result.get_ok (B.Domains.of_int domains))
            ~on_listening:(fun port -> Printf.printf "READY %d\n%!" port) listener
            ~with_worker:(fun worker serve ->
              let app = Handlers.app 64 in
              let index = B.Worker.index worker and before = Gc.allocated_bytes () in
              Fun.protect (fun () -> serve app)
                ~finally:(fun () -> allocated.(index) <- Gc.allocated_bytes () -. before)))))
        (fun () -> Eio.Promise.await stop)));
  if Atomic.get Experiment.active <> 0 then failwith "HTTP flow still counted after shutdown";
  Printf.printf "STATS {\"requested_domains\":%d,\"domains_seen\":%d,\"connections\":%d,\"peak_active\":%d,\"managed_allocated_bytes\":%.0f}\n%!"
    domains (Experiment.domain_count ()) (Atomic.get Experiment.connections) (Atomic.get Experiment.peak)
    (Array.fold_left (+.) 0. allocated)
