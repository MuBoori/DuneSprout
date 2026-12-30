open Framework_http_internal
module H = Framework_http.Http
module Listener = Framework_http_bootstrap
module L = Listener.Lifecycle
module Log = Framework_core.Scoped_log

let get = function Ok value -> value | Error _ -> failwith "invalid reuse fixture"
let path name = get (Framework_core.Safe_url.of_string name)

let endpoint name target =
  get (H.public_get ~name ~path:(path target) ~reason:"Loopback reuse fixture")

let routes () =
  let get_route name target handler = H.route (endpoint name target) (fun () () -> handler ()) in
  let fixed status =
    let name = string_of_int status in
    get_route ("status." ^ name) ("/" ^ name) (fun () -> H.text ~status "suppressed") in
  let head = get (Declaration.public_head ~name:"head" ~path:(path "/head")
    ~reason:"Loopback reuse fixture") in
  let head = Contract.route (Contract.bind head ~prepare:(fun _ _ -> Ok ((),())))
    (fun () () -> H.text "suppressed head") in
  let form = get (Declaration.protected_post ~name:"echo" ~path:(path "/echo")
    ~policy:"fixture.same-origin-form") in
  let form = Contract.bind_linked_browser form ~serves:Action_post ~uses:[]
    ~with_frame:(fun _ use -> use ()) ~prepare:(fun _ request ->
      match Ingress.urlencoded request ~max_bytes:1024 ~max_fields:1 with
      | Ok ["name",value] -> Ok ((),value)
      | _ -> Error Invalid_input) in
  let form = Contract.route form (fun () value -> H.text value) in
  let protected = get (Declaration.protected_numeric_get ~name:"owned.item" ~prefix:(path "/owned")
    ~parameter:"id" ~policy:"fixture.owner") in
  let protected = Contract.bind_protected_numeric_browser protected ~with_frame:(fun _ use -> use ())
    ~prepare:(fun _ input id ->
      match Ingress.cookie_field input with
      | One "fixture=owner" when H.Numeric_id.to_int64 id = 9L -> Ok ()
      | Absent | One _ | Multiple -> Error Forbidden) in
  let authorized = ref 0 in
  let owned = H.route_numeric protected (fun () _ ->
    incr authorized;
    H.text (Printf.sprintf "owned %d" !authorized)) in
  let retained = ref None and retained_log = ref None in
  let check_service_closed () =
    Option.iter (fun service -> assert (H.call_request service () = Error H.Closed)) !retained in
  let check_request_closed () =
    check_service_closed ();
    Option.iter (fun log -> assert (Log.emit log Info Checkpoint = Closed)) !retained_log in
  let counter = L.resource ~name:"request-counter" ~acquire:(fun ~sw:_ ->
    let value = ref 0 in Ok (fun () -> incr value; !value)) ~release:(fun _ -> check_service_closed ()) in
  let scoped = L.route (endpoint "scoped" "/scoped") ~provider:counter (fun service () () ->
    check_request_closed ();
    retained := Some service;
    retained_log := H.request_logger ();
    assert (Option.is_some !retained_log);
    let trace = Option.get (H.current_trace ()) |> Framework_core.Trace_id.to_string in
    let first = get (H.call_request service ()) in
    let second = get (H.call_request service ()) in
    H.text (Printf.sprintf "%d %d %s" first second trace)) in
  let parked = L.resource ~name:"parked" ~acquire:(fun ~sw ->
    let entered, mark_entered = Eio.Promise.create () in
    Eio.Fiber.fork_daemon ~sw (fun () ->
      Fun.protect (fun () -> Eio.Promise.resolve mark_entered (); Eio.Fiber.await_cancel ())
        ~finally:(fun () -> check_service_closed (); print_endline "DRAINED"));
    Eio.Promise.await entered;
    Ok (fun () -> print_endline "PARKED"; Eio.Fiber.await_cancel ()))
    ~release:(fun _ -> check_service_closed (); print_endline "RELEASED") in
  let park = L.route (endpoint "park" "/park") ~provider:parked (fun service () () ->
    retained := Some service;
    retained_log := H.request_logger ();
    ignore (get (H.call_request service ()));
    H.text "unexpected") in
  let probe = get_route "probe" "/probe" (fun () -> print_endline "PROBE"; H.text "probe") in
  let failure = get_route "failure" "/failure" (fun () -> failwith "private reuse fixture diagnostic") in
  let app = get (H.create ([get_route "health" "/health" (fun () -> H.text "ok"); head;
                            form; owned; scoped; park; probe; failure] @ List.map fixed [204;205;304])) in
  app,check_request_closed

let () = Eio_main.run @@ fun env ->
  let clock = Eio.Stdenv.mono_clock env in
  let request_timeout = if Sys.argv.(1) = "short" then 0.35 else 8. in
  let keep_alive = Sys.argv.(1) <> "close" in
  let on_listening port = Printf.printf "LISTENING %d\n%!" port in
  let with_app serve =
    let app, check_request_closed = routes () in
    Fun.protect ~finally:check_request_closed (fun () -> serve (Log.Adapter.sink ignore) app) in
  Eio.Fiber.first
    (fun () -> Eio.Switch.run @@ fun sw ->
      match Sys.getenv_opt "FRAMEWORK_TEST_HTTP_DOMAINS" with
      | None -> with_app (fun log_sink app ->
          get (Listener.run ~sw ~net:(Eio.Stdenv.net env) ~clock ~port:0 ~request_timeout ~keep_alive
            ~max_connections:2 ~max_header_bytes:1024 ~max_body_bytes:1024
            ~trace_random:(Eio.Stdenv.secure_random env) ~log_sink ~on_listening app))
      | Some count ->
          let validated = get (Listener.validate ~clock ~port:0 ~request_timeout ~keep_alive
            ~max_connections:2 ~max_header_bytes:1024 ~max_body_bytes:1024 ()) in
          let domains = get (Listener.Domains.of_int (int_of_string count)) in
          get (Listener.run_workers_validated ~sw ~env ~domains ~on_listening validated
            ~with_worker:(fun _ serve -> with_app (fun log_sink app -> serve ~log_sink app))))
    (fun () ->
      let input = Eio.Buf_read.of_flow (Eio.Stdenv.stdin env) ~max_size:16 in
      assert (Eio.Buf_read.line input = "STOP"));
  assert (H.current_trace () = None && H.request_logger () = None)
