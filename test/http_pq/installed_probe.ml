open Framework_http
module Bootstrap = Framework_http_pq_bootstrap

let fixture clock entered cancel =
  let url path = Result.get_ok (Framework_core.Safe_url.of_string path) in
  let read = Result.get_ok (Http.public_numeric_get ~name:"pq.reading" ~prefix:(url "/reading")
      ~parameter:"number" ~reason:"public PQ loopback fixture") in
  let endpoint name = Result.get_ok (Http.public_get ~name:("pq." ^ name) ~path:(url ("/" ^ name))
      ~reason:"public PQ loopback fixture") in
  let reading () number =
    incr entered;
    Http.text ("reading=" ^ Int64.to_string (Http.Numeric_id.to_int64 number)) in
  let slow () () =
    incr entered;
    Eio.Time.Mono.sleep clock 3.;
    Http.text "unexpected late response" in
  let failed () () = incr entered; failwith "private synthetic marker" in
  let oversize () () = incr entered; Http.text (String.make 8192 'x') in
  let head =
    let open Framework_http_internal in
    let declaration = Result.get_ok (Declaration.public_head ~name:"pq.head"
        ~path:(url "/head") ~reason:"public PQ loopback fixture") in
    let binding = Contract.bind declaration ~prepare:(fun _ _ -> Ok ((), ())) in
    Http.route binding (fun () () -> incr entered; Http.text "head-only payload") in
  let peer_route =
    let open Framework_http_internal in
    let declared = Result.get_ok (Declaration.public_get ~name:"pq.peer"
        ~path:(url "/peer") ~reason:"check the accepted socket") in
    let prepare _ ingress = match Ingress.connected_peer ingress, Ingress.bound_origin ingress with
      | Some (`Tcp (ip, port)), None when ip = Eio.Net.Ipaddr.V4.loopback -> Ok ((), port)
      | _ -> Error Contract.Unavailable in
    Http.route (Contract.bind declared ~prepare) (fun () port ->
      incr entered; Http.text (string_of_int port)) in
  let cancelled () () = incr entered; Eio.Promise.resolve cancel (); Eio.Fiber.await_cancel () in
  Result.get_ok (Http.create [Http.route_numeric read reading;
    Http.route (endpoint "slow") slow; Http.route (endpoint "raise") failed;
    Http.route (endpoint "cancel") cancelled; Http.route (endpoint "oversize") oversize; head; peer_route])

let rejected_routes binding =
  let open Framework_http_internal in
  let path = Result.get_ok (Framework_core.Safe_url.of_string "/account") in
  let prepare _ _ = Ok ((), ()) in
  let with_frame _ _ = failwith "public registry invoked a browser binding" in
  let endpoint = match binding with
    | "browser-public" ->
        let declared = Result.get_ok (Declaration.browser_public_get ~name:"account"
          ~path ~reason:"synthetic browser route") in
        Contract.bind_browser declared ~with_frame ~prepare
    | "signed" ->
        let declared = Result.get_ok (Declaration.protected_read ~meth:Declaration.Get
          ~name:"account" ~path ~policy:"signed_url") in
        Contract.bind_signed declared ~prepare
    | "protected" ->
        let declared = Result.get_ok (Declaration.protected_read ~meth:Declaration.Get
          ~name:"account" ~path ~policy:"accounts.read") in
        Contract.bind declared ~prepare
    | _ -> invalid_arg "unknown fixture registry" in
  Result.get_ok (Http.create [Http.route endpoint (fun () () -> failwith "nonpublic route ran")])

let label = function
  | Ok () -> "ADMITTED"
  | Error Bootstrap.Invalid_configuration -> "CONFIG_REFUSED"
  | Error Bootstrap.Invalid_environment -> "ENV_REFUSED"
  | Error Bootstrap.Production_disabled -> "PRODUCTION_REFUSED"
  | Error Bootstrap.Nonpublic_routes -> "NONPUBLIC_REFUSED"
  | Error Bootstrap.Helper_refused -> "HELPER_REFUSED"
  | Error Bootstrap.Credentials_refused -> "CREDENTIALS_REFUSED"
  | Error Bootstrap.Bind_refused -> "BIND_REFUSED"
  | Error Bootstrap.Accept_refused -> "ACCEPT_REFUSED"
  | Error Bootstrap.Peer_refused -> "TLS_REFUSED"
  | Error Bootstrap.Request_refused -> "HTTP_REFUSED"
  | Error Bootstrap.Output_refused -> "OUTPUT_REFUSED"
  | Error Bootstrap.Timed_out -> "TIMED_OUT"
  | Error Bootstrap.Transport_refused -> "CONTROL_REFUSED"
  | Error Bootstrap.Cleanup_failed -> "CLEANUP_FAILED"

let () =
  let entered = ref 0 in
  let run material helper work_directory dns_name registry port =
    Eio_main.run @@ fun env ->
    let scope_finished, cancel = Eio.Promise.create () in
    let app = match registry with
      | None -> fixture (Eio.Stdenv.mono_clock env) entered cancel
      | Some binding -> rejected_routes binding in
    match Bootstrap.public_routes app,
      Bootstrap.configuration ~helper ~work_directory ~credentials:material ~dns_name ~port with
    | Ok routes, Ok config ->
        Eio.Fiber.first (fun () ->
          Bootstrap.serve_one env config routes ~on_listening:(Printf.printf "READY %d\n%!")
          |> label)
          (fun () -> Eio.Promise.await scope_finished; "CANCELLED")
    | Error error, _ | _, Error error -> label (Error error) in
  let outcome = match Array.to_list Sys.argv with
    | [_; material; helper; work_directory; dns_name] ->
        run material helper work_directory dns_name None 0
    | [_; material; helper; work_directory; dns_name; "--registry"; binding] ->
        run material helper work_directory dns_name (Some binding) 0
    | [_; material; helper; work_directory; dns_name; "--port"; port] ->
        run material helper work_directory dns_name None (int_of_string port)
    | _ -> "CONFIG_REFUSED" in
  Printf.printf "TYPED_HANDLER %d\n%s\n%!" !entered outcome;
  exit (if outcome = "ADMITTED" then 0 else 1)
