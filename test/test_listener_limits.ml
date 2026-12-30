let () =
  Unix.putenv "FRAMEWORK_ENV" "test";
  Eio_main.run @@ fun env -> Eio.Switch.run @@ fun sw ->
  let net = Eio.Stdenv.net env and clock = Eio.Stdenv.mono_clock env in
  let callbacks = ref 0 in
  let app = Result.get_ok (Framework_http.Http.create []) in
  List.iter (fun max_connections ->
    assert (Framework_http_bootstrap.run ~sw ~net ~clock ~port:0 ~max_connections
      ~on_listening:(fun _ -> incr callbacks) app = Error Invalid_limits)) [0; -1];
  assert (!callbacks = 0)
