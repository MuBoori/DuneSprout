let () = Eio_main.run @@ fun env -> Eio.Switch.run @@ fun sw ->
  let registry = Result.get_ok (Framework_http.Http.create [Handler.bind (Provider.endpoint ())]) in
  let clock = Eio.Stdenv.mono_clock env in
  assert (Framework_http_bootstrap.validate ~clock ~port:0 () = Error Production_listener_disabled);
  let _run_checked = Framework_http_bootstrap.run_validated ~sw ~net:(Eio.Stdenv.net env) in
  match Framework_http_bootstrap.run ~sw ~net:(Eio.Stdenv.net env) ~clock:(Eio.Stdenv.mono_clock env) registry with
  | Error Production_listener_disabled -> print_endline "composed"
  | _ -> failwith "expected production profile guard"
