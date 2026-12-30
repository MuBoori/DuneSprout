module H = Framework_http.Http
module Bootstrap = Framework_http_bootstrap
module L = Bootstrap.Lifecycle
module G = L.Graph
module Log = Framework_core.Scoped_log

let ( let* ) = L.bind
let get = function Ok x -> x | Error _ -> failwith "fixture declaration refused"
let path value = get (Framework_core.Safe_url.of_string value)
let mark text = print_endline text
let resource name value =
  L.resource ~name ~acquire:(fun ~sw:_ -> mark ("boot " ^ name); Ok value)
    ~release:(fun _ -> mark ("release " ^ name))

let sink = Log.Adapter.sink (fun record ->
  let fields = Log.fields record in
  match List.assoc_opt "marker" fields with
  | Some "refused" -> failwith "sink-secret-sentinel"
  | Some "deferred" -> Eio.Fiber.yield ()
  | _ ->
      let fields = List.map (fun (name,value) -> name ^ "=" ^ value) fields in
      mark ("LOG " ^ String.concat " " fields))

let endpoint name = get (H.public_get ~name ~path:(path ("/" ^ name)) ~reason:"Lifecycle fixture")

let main env =
  let clock = Eio.Stdenv.mono_clock env in
  assert (H.current_trace () = None);
  assert (H.request_logger () = None);
  let listener = get (Bootstrap.validate ~clock ~port:0 ~request_timeout:2. ()) in
  let application = G.key "application" in
  let program = get (G.compile [G.binding application ~needs:(G.constant "installed")
    ~acquire:(fun title ~sw:_ -> mark "boot application"; Ok title)
    ~release:(fun _ -> mark "release application")] (G.require application)) in
  get (L.run program (fun title ->
    let previous = ref None and previous_logger = ref None in
    let variable name before =
      L.resource ~name ~acquire:(fun ~sw:_ ->
        mark ("boot " ^ name);
        let count = ref 0 in
        Ok (fun () -> before (); incr count; !count))
        ~release:(fun _ -> mark ("release " ^ name)) in
    let answer token =
      match H.call_request token () with
      | Ok count -> H.text (Printf.sprintf "%s %d" title count)
      | Error H.Closed -> H.text ~status:503 "closed" in
    let after_once () =
      let escaped = Option.get !previous in
      assert (H.call_request escaped () = Error H.Closed);
      mark "revoked once" in
    let before_once = G.key "before-once" in
    let once = G.key "once" in
    let before = G.binding before_once ~needs:(G.constant ())
      ~acquire:(fun () ~sw:_ -> mark "boot before-once"; Ok ())
      ~release:(fun () -> mark "release before-once") in
    let counter = G.binding once ~needs:(G.require before_once)
      ~acquire:(fun () ~sw:_ ->
        mark "boot once";
        let count = ref 0 in
        Ok (fun () -> incr count; !count))
      ~release:(fun _ -> after_once (); mark "release once") in
    let once_plan = get (G.compile [counter;before] (G.require once)) in
    let once = L.route (endpoint "once") ~provider:once_plan
      (fun request () () ->
        let previous_closed = match !previous with
          | None ->
              Domain.join (Domain.spawn (fun () -> H.call_request request () = Error H.Closed))
          | Some old -> H.call_request old () = Error H.Closed in
        if not previous_closed then failwith "previous request still live";
        previous := Some request;
        let logger = Option.get (H.request_logger ()) in
        (match !previous_logger with
         | Some stale -> assert (Log.emit stale Info Checkpoint = Closed)
         | None -> assert (Domain.join (Domain.spawn (fun () -> Log.emit logger Info Checkpoint)) = Closed));
        previous_logger := Some logger;
        answer request) in
    let arrivals = ref 0 in
    let ready, release_pair = Eio.Promise.create () in
    let before_pair () =
      incr arrivals;
      if !arrivals = 2 then Eio.Promise.resolve release_pair ();
      Eio.Promise.await ready in
    let pair = L.route (endpoint "pair") ~provider:(variable "pair" before_pair)
      (fun request () () -> answer request) in
    let parked =
      L.resource ~name:"cancel"
        ~acquire:(fun ~sw ->
          mark "boot cancel";
          let entered, signal = Eio.Promise.create () in
          Eio.Fiber.fork_daemon ~sw (fun () ->
            Fun.protect (fun () ->
              Eio.Promise.resolve signal ();
              Eio.Fiber.await_cancel ())
              ~finally:(fun () -> mark "drain cancel"));
          Eio.Promise.await entered;
          Ok (fun () -> mark "use cancel"; Eio.Fiber.await_cancel ()))
        ~release:(fun _ -> mark "release cancel") in
    let cancel = L.route (endpoint "cancel") ~provider:parked
      (fun request () () ->
        assert (H.current_trace () <> None);
        answer request) in
    let refused =
      let* () = resource "refused-first" () in
      L.resource ~name:"refused-second" ~acquire:(fun ~sw:_ -> Error ())
        ~release:(fun _ -> assert false) in
    let refuse = L.route (endpoint "refuse") ~provider:refused
      (fun _ () () -> assert false) in
    let paged_endpoint = get (H.public_paged_get ~name:"paged" ~path:(path "/paged")
      ~reason:"Typed lifecycle fixture" ~default_per_page:5) in
    let paged = L.route paged_endpoint ~provider:(variable "paged" (fun () -> ()))
      (fun request () _ -> answer request) in
    let trace_arrivals = ref 0 in
    let both_traces, pair_traces = Eio.Promise.create () in
    let await_traces () =
      incr trace_arrivals;
      if !trace_arrivals = 2 then Eio.Promise.resolve pair_traces ();
      Eio.Promise.await both_traces in
    let traced = L.route (endpoint "trace") ~provider:(L.return (fun () -> ()))
      (fun _ () () ->
        let id = Option.get (H.current_trace ()) in
        let logger = Option.get (H.request_logger ()) in
        Eio.Fiber.both await_traces (fun () ->
          assert (H.current_trace () = Some id);
          assert (Log.emit logger Info Checkpoint = Recorded));
        H.text (Framework_core.Trace_id.to_string id)) in
    let exception_route = H.route (endpoint "fail") (fun () () ->
      assert (H.current_trace () <> None);
      failwith "handler-credential-sentinel") in
    let bounded = H.route (endpoint "bounded") (fun () () ->
      let logger = Option.get (H.request_logger ()) in
      assert (Log.emit logger Warn Refused = Dropped);
      assert (Log.emit logger Warn Deferred = Dropped);
      for _ = 1 to 14 do assert (Log.emit logger Debug Checkpoint = Recorded) done;
      assert (Log.emit logger Error Completed = Limited);
      H.text (Framework_core.Trace_id.to_string (Option.get (H.current_trace ())))) in
    let shutdown = H.route (endpoint "shutdown") (fun () () ->
      let logger = Option.get (H.request_logger ()) in
      assert (Log.emit logger Info Checkpoint = Recorded);
      mark "shutdown request active";
      Eio.Fiber.await_cancel ()) in
    let registry = get (H.create [once;pair;cancel;refuse;paged;traced;exception_route;bounded;shutdown]) in
    let control = Eio.Buf_read.of_flow ~max_size:16 (Eio.Stdenv.stdin env) in
    Eio.Fiber.first (fun () ->
      Eio.Switch.run (fun sw ->
        get (Bootstrap.run_validated ~sw ~net:(Eio.Stdenv.net env)
          ~trace_random:(Eio.Stdenv.secure_random env) ~log_sink:sink
          ~on_listening:(fun port -> mark (Printf.sprintf "LISTENING %d" port)) listener registry)))
      (fun () -> assert (Eio.Buf_read.line control = "STOP"));
    assert (H.current_trace () = None && H.request_logger () = None);
    assert (Log.emit (Option.get !previous_logger) Info Checkpoint = Closed)))

let () = Eio_main.run main
