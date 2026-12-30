let () = Eio_main.run @@ fun env -> Eio.Switch.run @@ fun sw ->
  Result.get_ok (Browser_fixture_root.with_runtime ~domain_mgr:(Eio.Stdenv.domain_mgr env) (fun runtime ->
    let app = Browser_fixture_root.application runtime in
    match Framework_http_bootstrap.run ~sw ~net:(Eio.Stdenv.net env) ~clock:(Eio.Stdenv.mono_clock env)
      ~port:0 ~on_listening:(fun port -> Printf.printf "LISTENING 127.0.0.1:%d\n%!" port) app with
    | Ok () -> Ok ()
    | Error _ -> failwith "fixture listener unavailable"))
