module Sys = struct
  include Sys
  let getenv_opt name =
    if name = "FRAMEWORK_ACCOUNTS_DATABASE_URL" then Events.report "config.read";
    Sys.getenv_opt name
end
module Eio_main = struct
  let run fn = Eio_main.run @@ fun env ->
    match Sys.getenv_opt "FRAMEWORK_TEST_CANCEL_STDIN" with
    | None -> fn env
    | Some _ -> Eio.Fiber.first (fun () -> fn env) (fun () ->
        let input = Eio.Buf_read.of_flow ~max_size:32 (Eio.Stdenv.stdin env) in
        assert (Eio.Buf_read.line input = "cancel");
        0)
end
module Account_bootstrap = struct
  include Account_bootstrap
  let with_live ~stdenv ~domain_mgr ~config fn =
    with_live ~stdenv ~domain_mgr ~config (fun live ->
      Events.bracket "listener.scope" (fun () -> fn live))
end
module Framework_http_bootstrap = struct
  include Framework_http_bootstrap
  let run_validated ~sw ~net ?trace_random ?log_sink ~on_listening validated registry =
    let notify port = Events.report "listening.callback"; on_listening port in
    run_validated ~sw ~net ?trace_random ?log_sink ~on_listening:notify validated registry
  let run_workers_validated ~sw ~env ~domains ~on_listening validated ~with_worker =
    let notify port = Events.report "listening.callback"; on_listening port in
    Events.serve_workers env (Domains.count domains) (fun () ->
      run_workers_validated ~sw ~env ~domains ~on_listening:notify validated
        ~with_worker:(fun worker serve ->
          Events.register (Worker.index worker);
          with_worker worker serve))
end
