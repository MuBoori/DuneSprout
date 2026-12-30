(* Observe the serving domain outside the actual demo's registry/transport.
   SIGTERM asks the fixture to join every worker before printing the total. *)
let accounted = Atomic.make 0

let with_serving_counter fn =
  let before = Gc.allocated_bytes () in
  Fun.protect fn ~finally:(fun () ->
    let delta = Gc.allocated_bytes () -. before in
    ignore (Atomic.fetch_and_add accounted (int_of_float delta)))

module Framework_http_bootstrap = struct
  include Framework_http_bootstrap

  let run_validated ~sw ~net ~trace_random ~on_listening validated registry =
    with_serving_counter (fun () ->
      run_validated ~sw ~net ~trace_random ~on_listening validated registry)

  let run_workers_validated ~sw ~env ~domains ~on_listening validated ~with_worker =
    run_workers_validated ~sw ~env ~domains ~on_listening validated
      ~with_worker:(fun worker serve ->
        with_worker worker (fun registry -> with_serving_counter (fun () -> serve registry)))
end

module Eio_main = struct
  let run fn = Eio_main.run @@ fun env ->
    let stopping, stop = Eio.Promise.create () in
    let previous = Sys.signal Sys.sigterm
      (Sys.Signal_handle (fun _ -> ignore (Eio.Promise.try_resolve stop ()))) in
    let result = Fun.protect ~finally:(fun () -> Sys.set_signal Sys.sigterm previous)
      (fun () -> Eio.Fiber.first (fun () -> fn env) (fun () -> Eio.Promise.await stopping; 0)) in
    Printf.printf "SERVING_ALLOCATED_BYTES %d\n%!" (Atomic.get accounted);
    result
end
