module B = Observed_transport
module H = Framework_http.Http
let ok = Result.get_ok
let endpoint ?(reason="Worker test") () =
  ok (H.public_get ~name:"probe" ~path:(ok (Framework_core.Safe_url.of_string "/probe")) ~reason)
let route endpoint = H.route endpoint (fun () () -> H.text "ok")
let app routes = ok (H.create routes)
let empty () = app []
let domains n = ok (B.Domains.of_int n)
let config env ?(port=0) ?(cap=8) () =
  ok (B.validate ~clock:(Eio.Stdenv.mono_clock env) ~port ~keep_alive:true ~max_connections:cap ())
let listen env ?(port=0) ?(cap=8) ?(on_listening=fun _ -> failwith "unexpected bind") n with_worker =
  Eio.Switch.run @@ fun sw ->
  B.run_workers_validated ~sw ~env ~domains:(domains n) (config env ~port ~cap ()) ~on_listening ~with_worker

let refused env expected n factory =
  let binds = Atomic.get Probe.binds and bound = ref false in
  assert (listen env ~on_listening:(fun _ -> bound := true) n factory = Error expected);
  assert (not !bound && Atomic.get Probe.binds = binds)

let ownership env =
  List.iter (fun n -> assert (B.Domains.of_int n = Error B.Invalid_limits)) [min_int;-1;0;5;max_int];
  for n = 1 to 4 do assert (B.Domains.count (domains n) = n) done;
  refused env B.Worker_startup_failed 2 (fun _ _ -> ());
  let retained = ref None in
  refused env B.Worker_startup_failed 1 (fun _ serve -> retained := Some (fun () -> serve (empty ())));
  (match (Option.get !retained) () with () -> assert false | exception B.Worker_refused B.Invalid_worker -> ());
  let revoked = Atomic.make false in
  refused env B.Worker_startup_failed 1 (fun _ serve ->
    Domain.at_exit (fun () ->
      match serve (empty ()) with
      | () -> ()
      | exception B.Worker_refused B.Invalid_worker -> Atomic.set revoked true));
  assert (Atomic.get revoked);
  let parent_sink = Framework_core.Scoped_log.Adapter.sink ignore in
  refused env B.Invalid_worker 1 (fun _ serve -> serve ~log_sink:parent_sink (empty ()));
  let parent_endpoint = endpoint () in
  let parent_route = route parent_endpoint in
  let parent_app = app [] in
  List.iter (fun build -> refused env B.Invalid_worker 2 (fun _ serve -> serve (build ())))
    [(fun () -> parent_app); (fun () -> app [parent_route]); (fun () -> app [route parent_endpoint])];
  refused env B.Invalid_worker 1 (fun _ serve ->
    let local = endpoint () in
    let foreign_route = Eio.Domain_manager.run (Eio.Stdenv.domain_mgr env) (fun () -> route local) in
    serve (app [foreign_route]));
  refused env B.Invalid_worker 1 (fun _ serve ->
    Eio.Domain_manager.run (Eio.Stdenv.domain_mgr env) (fun () -> serve (empty ())));
  refused env B.Invalid_worker 1 (fun _ serve ->
    Eio.Switch.run @@ fun sw ->
    Eio.Fiber.fork ~sw (fun () -> serve (empty ()));
    Eio.Fiber.await_cancel ());
  (* Re-enter while the first handover is waiting for the other worker. *)
  let entered, send_entered = Eio.Promise.create () in
  refused env B.Invalid_worker 2 (fun worker serve ->
    if B.Worker.index worker = 0 then Eio.Switch.run (fun sw ->
      Eio.Fiber.fork ~sw (fun () -> Eio.Promise.await entered; serve (empty ()));
      serve (empty ()))
    else (Eio.Promise.resolve send_entered (); Eio.Fiber.await_cancel ()));
  refused env B.Manifest_mismatch 2 (fun w serve ->
    serve (app [route (endpoint ~reason:("Worker " ^ string_of_int (B.Worker.index w)) ())]));
  let cleanup = Atomic.make 0 in
  refused env B.Worker_startup_failed 3 (fun w serve ->
    Fun.protect ~finally:(fun () -> Atomic.incr cleanup) @@ fun () ->
    if B.Worker.index w = 2 then failwith "private factory detail" else serve (empty ()));
  assert (Atomic.get cleanup = 3)

let address port = `Tcp (Eio.Net.Ipaddr.V4.loopback, port)
let with_connection env port f = Eio.Switch.run @@ fun sw ->
  f (Eio.Net.connect ~sw (Eio.Stdenv.net env) (address port))
let rebind env port = Eio.Switch.run @@ fun sw ->
  ignore (Eio.Net.listen ~sw ~reuse_addr:true ~backlog:1 (Eio.Stdenv.net env) (address port))

let startup_barrier env =
  let started = Atomic.make 0 and binds = Atomic.get Probe.binds in
  let gates = Array.init 3 (fun _ -> Eio.Promise.create ()) in
  let reached = Array.init 3 (fun _ -> Eio.Promise.create ()) in
  let callback, notify = Eio.Promise.create () in
  Eio.Fiber.first
    (fun () -> ignore (listen env ~on_listening:(Eio.Promise.resolve notify) 3 (fun worker serve ->
      let index = B.Worker.index worker in
      Atomic.incr started; Eio.Promise.resolve (snd reached.(index)) ();
      Eio.Promise.await (fst gates.(index)); serve (empty ()))); assert false)
    (fun () ->
      Array.iteri (fun index (entered, _) ->
        Eio.Promise.await entered;
        assert (Atomic.get started = index+1 && Atomic.get Probe.binds = binds);
        Eio.Promise.resolve (snd gates.(index)) ()) reached;
      ignore (Eio.Promise.await callback);
      assert (Atomic.get Probe.binds = binds+1))

let ready_worker_failure env =
  let fail, trigger = Eio.Promise.create () and stopped, mark_stopped = Eio.Promise.create () in
  let drained = Atomic.make false in
  refused env B.Worker_startup_failed 2 (fun w serve ->
    if B.Worker.index w = 0 then
      Fun.protect ~finally:(fun () -> Eio.Cancel.protect (fun () ->
        let timeout = Eio.Time.Timeout.seconds (Eio.Stdenv.mono_clock env) 1. in
        let peer = Eio.Time.Timeout.run timeout (fun () -> Eio.Promise.await stopped; Ok ()) in
        Atomic.set drained (Result.is_ok peer))) (fun () ->
          Eio.Switch.run @@ fun sw ->
          Eio.Fiber.fork ~sw (fun () -> Eio.Promise.await fail; failwith "ready worker fault");
          serve (empty ()))
    else Fun.protect ~finally:(fun () -> Eio.Promise.resolve mark_stopped ())
        (fun () -> Eio.Promise.resolve trigger (); Eio.Fiber.await_cancel ()));
  if not (Atomic.get drained) then failwith "initializing peer remained live during ready worker drain"

let[@inline never] raise_sibling_oom () = raise Out_of_memory

let has_sibling_origin trace =
  Printexc.backtrace_slots trace |> Option.fold ~none:false ~some:(Array.exists (fun slot ->
    Printexc.Slot.name slot |> Option.fold ~none:false ~some:(String.ends_with ~suffix:".raise_sibling_oom")))

let failure_during_bind env =
  let trigger, fail = Eio.Promise.create () and unwound, confirm = Eio.Promise.create () in
  let port = ref 0 and callbacks = ref 0 and accepts = Atomic.make 0 and cleaned = Atomic.make 0 in
  Probe.after_bind := (fun p ->
    port := p; Eio.Promise.resolve fail ();
    (* Return the real bound socket only after the ready worker reported the
       failure and its factory unwound. The coordinator can still be cancelled. *)
    Eio.Cancel.protect (fun () -> Eio.Promise.await unwound));
  Probe.before_accept := (fun () -> Atomic.incr accepts);
  let trace = Fun.protect ~finally:(fun () -> Probe.after_bind := ignore; Probe.before_accept := ignore) (fun () ->
    match listen env ~on_listening:(fun _ -> incr callbacks) 2 (fun w serve ->
      Fun.protect ~finally:(fun () ->
        Atomic.incr cleaned;
        if B.Worker.index w = 0 then Eio.Promise.resolve confirm ()) @@ fun () ->
      Eio.Switch.run @@ fun sw ->
      if B.Worker.index w = 0 then Eio.Fiber.fork ~sw (fun () ->
        Eio.Promise.await trigger;
        Printexc.record_backtrace true;
        raise_sibling_oom ());
      serve (empty ())) with
    | _ -> failwith "sibling fatal failure lost"
    | exception Out_of_memory -> Printexc.get_raw_backtrace ()) in
  let origin = has_sibling_origin trace in
  assert (!port <> 0 && Atomic.get cleaned = 2);
  rebind env !port;
  if !callbacks <> 0 || Atomic.get accepts <> 0 || not origin then
    failwith (Printf.sprintf "failure during bind: callbacks=%d accepts=%d sibling_origin=%b\n%s"
      !callbacks (Atomic.get accepts) origin (Printexc.raw_backtrace_to_string trace))

let sibling_failure_in_accept env =
  let waiting, fail = Eio.Promise.create () and port = ref 0 in
  Probe.before_accept := (fun () -> ignore (Eio.Promise.try_resolve fail ()));
  let trace = Fun.protect ~finally:(fun () -> Probe.before_accept := ignore) (fun () ->
    match listen env ~on_listening:(fun p -> port := p) 1 (fun _ serve ->
      Eio.Switch.run @@ fun sw ->
      Eio.Fiber.fork ~sw (fun () ->
        Eio.Promise.await waiting;
        Printexc.record_backtrace true;
        raise_sibling_oom ());
      serve (empty ())) with
    | _ -> failwith "accept loop lost sibling fatal failure"
    | exception Out_of_memory -> Printexc.get_raw_backtrace ()) in
  assert (has_sibling_origin trace); rebind env !port

let caught_sibling_fatal env =
  let trigger, fail = Eio.Promise.create () and cleaned = Atomic.make 0 in
  let caught = Atomic.make false in
  match listen env 2 (fun w serve ->
    Fun.protect ~finally:(fun () -> Atomic.incr cleaned) @@ fun () ->
    if B.Worker.index w = 0 then
      (try Eio.Switch.run (fun sw ->
         Eio.Fiber.fork ~sw (fun () -> Eio.Promise.await trigger; raise_sibling_oom ());
         serve (empty ()))
       with Out_of_memory -> Atomic.set caught true)
    else (Eio.Promise.resolve fail (); Eio.Fiber.await_cancel ())) with
  | _ -> failwith "factory swallowed a witnessed fatal"
  | exception Out_of_memory -> assert (Atomic.get caught && Atomic.get cleaned = 2)

let cancelled_binding env =
  let port = ref 0 and accepts = Atomic.make 0 and cleanup = Atomic.make 0 in
  Probe.before_accept := (fun () -> Atomic.incr accepts);
  Fun.protect ~finally:(fun () -> Probe.before_accept := ignore) (fun () ->
    match Eio.Switch.run (fun sw ->
      Eio.Cancel.protect (fun () ->
        match B.run_workers_validated ~sw ~env ~domains:(domains 4) (config env ())
          ~on_listening:(fun p -> port := p; Eio.Switch.fail sw Exit)
          ~with_worker:(fun _ serve -> Fun.protect ~finally:(fun () -> Atomic.incr cleanup)
            (fun () -> serve (empty ()))) with
        | _ -> failwith "outer switch cancellation lost"
        | exception Eio.Cancel.Cancelled _ -> ())) with
    | () -> assert false
    | exception Exit -> ());
  assert (Atomic.get cleanup = 4 && Atomic.get accepts = 0); rebind env !port

let cancelled_startup env =
  let entered, mark = Eio.Promise.create () and cleanup = Atomic.make 0 in
  Eio.Fiber.first (fun () -> ignore (listen env 3 (fun w serve ->
    Fun.protect ~finally:(fun () -> Atomic.incr cleanup) @@ fun () ->
    if B.Worker.index w = 1 then (Eio.Promise.resolve mark (); Eio.Fiber.await_cancel ())
    else serve (empty ()))); assert false) (fun () -> Eio.Promise.await entered);
  assert (Atomic.get cleanup = 2);
  Eio.Switch.run @@ fun sw ->
  let occupied = Eio.Net.listen ~sw ~reuse_addr:true ~backlog:1 (Eio.Stdenv.net env) (address 0) in
  let port = match Eio.Net.listening_addr occupied with `Tcp (_,p) -> p | _ -> assert false in
  let bound = ref false in
  assert (listen env ~port ~on_listening:(fun _ -> bound := true) 3 (fun _ serve -> serve (empty ()))
          = Error B.Worker_startup_failed);
  assert (not !bound)

let request port target = Printf.sprintf "GET %s HTTP/1.1\r\nHost: 127.0.0.1:%d\r\n\r\n" target port
let response input =
  let code = Eio.Buf_read.line input in
  let rec headers len =
    match Eio.Buf_read.line input with
    | "" -> code, Eio.Buf_read.take len input
    | line when String.starts_with ~prefix:"content-length:" (String.lowercase_ascii line) ->
        headers (int_of_string (String.trim (String.sub line 15 (String.length line - 15))))
    | _ -> headers len in
  headers 0

let socket_workers env n =
  let ready, notify = Eio.Promise.create () in
  let started = Atomic.make 0 and cleaned = Atomic.make 0 and callbacks = ref 0 in
  let seen = Array.init n (fun _ -> Atomic.make false) in
  let deliveries = Array.init n (fun _ -> Atomic.make 0) and wrong_sink_domain = Atomic.make 0 in
  let turns = Http_worker_turns.create n in
  Probe.before_accept := Http_worker_turns.await_turn turns;
  let parent = Domain.self () and owners = Array.make n None in
  let assets = ok (B.Assets.load_static ~root:(Eio.Stdenv.cwd env) ["static/probe.css"]) in
  let bound = ref 0 in
  let serve_worker w (serve : ?log_sink:Framework_core.Scoped_log.Adapter.sink -> H.t -> unit) =
    let idx = B.Worker.index w in
    assert (Domain.self () <> parent && Atomic.fetch_and_add started 1 = idx && B.Worker.count w = n);
    Http_worker_turns.register idx;
    owners.(idx) <- Some (Domain.self ());
    let handler () () =
      assert (owners.(idx) = Some (Domain.self ()));
      Atomic.set seen.(idx) true;
      H.text (Framework_core.Trace_id.to_string (Option.get (H.current_trace ()))) in
    Fun.protect ~finally:(fun () -> Atomic.incr cleaned) @@ fun () ->
    let log_sink = Framework_core.Scoped_log.Adapter.sink (fun _ ->
      Atomic.incr deliveries.(idx);
      if owners.(idx) <> Some (Domain.self ()) then Atomic.incr wrong_sink_domain) in
    serve ~log_sink (app (H.route (endpoint ()) handler :: B.Assets.routes assets)) in
  let on_listening port =
    incr callbacks; assert (Atomic.get started = n); bound := port; Eio.Promise.resolve notify port in
  Fun.protect ~finally:(fun () -> Probe.before_accept := ignore) (fun () ->
    Eio.Fiber.first
      (fun () -> ignore (listen env ~cap:(2*n) ~on_listening n serve_worker); assert false)
      (fun () ->
        let port = Eio.Promise.await ready in
        for idx = n-1 downto 0 do
          Http_worker_turns.allow turns idx;
          with_connection env port @@ fun flow ->
          let input = Eio.Buf_read.of_flow ~max_size:16384 flow in
          let wire = request port "/probe" in
          Eio.Flow.copy_string (String.sub wire 0 11) flow;
          Eio.Fiber.yield ();
          Eio.Flow.copy_string (String.sub wire 11 (String.length wire - 11) ^ wire ^
                                request port "/build/static/probe.css") flow;
          let a = response input in let b = response input in
          assert (fst a = "HTTP/1.1 200 OK" && fst a = fst b && snd a <> snd b);
          let code, body = response input in
          assert (code = fst a && body = ".worker { color: green }\n");
          assert (Atomic.get seen.(idx))
        done;
        assert (Array.for_all Atomic.get seen);
        Http_worker_turns.allow turns 0;
        with_connection env port @@ fun flow ->
        Eio.Flow.copy_string "GET /probe HTTP/1.1\r\nHost: wrong\r\nContent-Length: 99999999\r\n\r\n" flow;
        assert (String.starts_with ~prefix:"HTTP/1.1 400" (Eio.Buf_read.line (Eio.Buf_read.of_flow ~max_size:4096 flow)))));
  assert (Array.for_all (fun count -> Atomic.get count >= 3) deliveries && Atomic.get wrong_sink_domain = 0);
  assert (List.length (List.sort_uniq compare (Array.to_list owners)) = n);
  assert (!callbacks = 1 && Atomic.get cleaned = n);
  rebind env !bound

let cap_and_failure env =
  let ready, notify = Eio.Promise.create () and crash, trigger = Eio.Promise.create () in
  let accepted = Atomic.get Probe.accepted and cleaned = Atomic.make 0 and bound = ref 0 in
  let result, finish = Eio.Promise.create () in
  Eio.Switch.run (fun sw ->
    Eio.Fiber.fork ~sw (fun () ->
      let r = listen env ~cap:2 ~on_listening:(fun p -> bound := p; Eio.Promise.resolve notify p) 4
          (fun w serve -> Fun.protect ~finally:(fun () -> Atomic.incr cleaned) @@ fun () ->
            Eio.Switch.run @@ fun local ->
            if B.Worker.index w = 0 then Eio.Fiber.fork ~sw:local (fun () ->
              Eio.Promise.await crash; failwith "private worker fault");
            serve (empty ())) in
      Eio.Promise.resolve finish r);
    let port = Eio.Promise.await ready in
    let clients = List.init 8 (fun _ -> Eio.Net.connect ~sw (Eio.Stdenv.net env) (address port)) in
    let clock = Eio.Stdenv.mono_clock env in
    while Atomic.get Probe.accepted - accepted < 2 do Eio.Time.Mono.sleep clock 0.001 done;
    Eio.Time.Mono.sleep clock 0.03;
    assert (Atomic.get Probe.accepted - accepted = 2);
    Eio.Promise.resolve trigger ();
    assert (Eio.Promise.await result = Error B.Worker_startup_failed);
    List.iter Eio.Flow.close clients);
  assert (Atomic.get cleaned = 4);
  rebind env !bound

let socket_fork_failure env fault =
  let bound = ref 0 and cleaned = Atomic.make 0 in
  let ready, notify = Eio.Promise.create () in
  Probe.next_fork := Some fault;
  Fun.protect ~finally:(fun () -> Probe.next_fork := None) (fun () ->
    Eio.Switch.run @@ fun sw ->
    Eio.Fiber.fork ~sw (fun () ->
      let port = Eio.Promise.await ready in
      ignore (Eio.Net.connect ~sw (Eio.Stdenv.net env) (address port)));
    assert (listen env ~on_listening:(fun port -> bound := port; Eio.Promise.resolve notify port) 3
      (fun _ serve -> Fun.protect ~finally:(fun () -> Atomic.incr cleaned) (fun () -> serve (empty ())))
      = Error B.Worker_startup_failed));
  assert (Atomic.get cleaned = 3); rebind env !bound

let fatal env =
  let bound = ref 0 and cleaned = Atomic.make 0 in
  (* Model the pinned semaphore's known OOM window: the slot has already been
     removed. Other domains may now be blocked on an irrecoverably depleted cap. *)
  Probe.after_acquire := (fun () -> raise Out_of_memory);
  Fun.protect ~finally:(fun () -> Probe.after_acquire := ignore) (fun () ->
    match listen env ~cap:1 ~on_listening:(fun p -> bound := p) 4 (fun _ serve ->
      Fun.protect ~finally:(fun () -> Atomic.incr cleaned)
        (fun () -> try serve (empty ()) with Out_of_memory -> ())) with
    | _ -> assert false
    | exception Out_of_memory -> ());
  assert (Atomic.get cleaned = 4); rebind env !bound

let handler_fatal env workers =
  let ready, notify = Eio.Promise.create () and bound = ref 0 and cleaned = Atomic.make 0 in
  let on_listening port = bound := port; Eio.Promise.resolve notify port in
  let with_app serve =
    let handler () () = Fun.protect ignore ~finally:(fun () -> raise Out_of_memory); H.text "unexpected" in
    Fun.protect ~finally:(fun () -> Atomic.incr cleaned) (fun () -> serve (app [H.route (endpoint ()) handler])) in
  Eio.Fiber.both
    (fun () ->
      match (if workers then ignore (listen env ~on_listening 3 (fun _ serve -> with_app (fun app -> serve app)))
        else Eio.Switch.run (fun sw -> with_app (fun app ->
          ignore (B.run_validated ~sw ~net:(Eio.Stdenv.net env) ~on_listening (config env ()) app)))) with
      | () -> failwith "listener suppressed a fatal handler failure"
      | exception Out_of_memory -> ())
    (fun () -> let port = Eio.Promise.await ready in
      with_connection env port @@ fun flow ->
      Eio.Flow.copy_string (request port "/probe") flow;
      let input = Eio.Buf_read.of_flow ~max_size:4096 flow in
      if Option.is_some (Eio.Buf_read.peek_char input) then failwith "fatal handler wrote a response");
  assert (Atomic.get cleaned = (if workers then 3 else 1)); rebind env !bound

let stop_peers_before_drain env =
  let ready, notify = Eio.Promise.create () and holding, entered = Eio.Promise.create () in
  let peer_stopped, mark_peer = Eio.Promise.create () and joined, mark_joined = Eio.Promise.create () in
  let drained = Atomic.make false and turns = Http_worker_turns.create 2 in
  Probe.before_accept := Http_worker_turns.await_turn turns;
  Fun.protect ~finally:(fun () -> Probe.before_accept := ignore) @@ fun () ->
  Eio.Fiber.both
    (fun () ->
      (match listen env ~on_listening:(Eio.Promise.resolve notify) 2 (fun worker serve ->
        let index = B.Worker.index worker in
        Http_worker_turns.register index;
        let first = ref true in
        let handler () () =
          if not !first then raise Out_of_memory;
          first := false;
          Fun.protect
            ~finally:(fun () -> Eio.Cancel.protect (fun () ->
              let timeout = Eio.Time.Timeout.seconds (Eio.Stdenv.mono_clock env) 1. in
              let stopped = Eio.Time.Timeout.run timeout (fun () -> Eio.Promise.await peer_stopped; Ok ()) in
              Atomic.set drained (Result.is_ok stopped)))
            (fun () -> Eio.Promise.resolve entered (); Eio.Fiber.await_cancel ()) in
        Fun.protect ~finally:(fun () -> if index = 1 then Eio.Promise.resolve mark_peer ())
          (fun () -> serve (app [H.route (endpoint ()) handler]))) with
       | _ -> failwith "missing worker fatal"
       | exception Out_of_memory -> ());
      Eio.Promise.resolve mark_joined ())
    (fun () ->
      let port = Eio.Promise.await ready in
      Eio.Switch.run @@ fun sw ->
      let send () =
        Http_worker_turns.allow turns 0;
        let flow = Eio.Net.connect ~sw (Eio.Stdenv.net env) (address port) in
        Eio.Flow.copy_string (request port "/probe") flow in
      send (); Eio.Promise.await holding; send (); Eio.Promise.await joined);
  if not (Atomic.get drained) then failwith "peer remained live during failing worker drain"

let permit_faults () =
  let slots = Eio.Semaphore.make 1 in
  let count = ref 0 and closed = ref 0 in
  let accept () = () and close () = incr closed and handle () = incr count in
  let run ~accept ~fork = B.Connection_slot.accept ~slots ~accept ~close ~fork ~handle in
  let fail f = match f () with () -> assert false | exception Exit -> () in
  let check handlers closes =
    assert (!count = handlers && !closed = closes && Eio.Semaphore.get_value slots = 1) in
  fail (fun () -> run ~accept:(fun () -> raise Exit) ~fork:(fun _ -> assert false));
  check 0 0;
  let queued = ref ignore in
  fail (fun () -> run ~accept ~fork:(fun child -> queued := child; raise Exit));
  !queued (); check 0 1;
  (* Closing an accepted flow can yield. The forked child must already have
     lost ownership when cleanup starts, even before the slot is available. *)
  let handled = ref false in
  let close_before_child () =
    incr closed;
    let child = !queued in queued := ignore; child () in
  fail (fun () -> B.Connection_slot.accept ~slots ~accept ~close:close_before_child
    ~handle:(fun () -> handled := true) ~fork:(fun child -> queued := child; raise Exit));
  assert (not !handled); check 0 2;
  fail (fun () -> run ~accept ~fork:(fun child -> child (); raise Exit));
  check 1 3;
  Eio.Switch.run (fun sw ->
    let entered, mark = Eio.Promise.create () and resume, release = Eio.Promise.create () in
    fail (fun () -> B.Connection_slot.accept ~slots ~accept ~close
      ~handle:(fun () -> incr count; Eio.Promise.resolve mark (); Eio.Promise.await resume)
      ~fork:(fun child -> Eio.Fiber.fork ~sw child; Eio.Promise.await entered; raise Exit));
    assert (Eio.Semaphore.get_value slots = 0 && !closed = 3);
    Eio.Promise.resolve release ());
  check 2 4;
  Eio.Fiber.first
    (fun () -> run ~accept:Eio.Fiber.await_cancel ~fork:(fun _ -> assert false))
    (fun () -> Eio.Fiber.yield ());
  check 2 4

let () =
  Unix.putenv "FRAMEWORK_ENV" "test";
  Printexc.record_backtrace true;
  Eio_main.run @@ fun env ->
  Eio.Time.with_timeout_exn (Eio.Stdenv.clock env) 30. @@ fun () ->
  permit_faults (); ownership env; startup_barrier env; ready_worker_failure env; cancelled_startup env; cancelled_binding env;
  for n = 1 to 4 do socket_workers env n done;
  failure_during_bind env; sibling_failure_in_accept env; caught_sibling_fatal env; stop_peers_before_drain env; cap_and_failure env; List.iter (handler_fatal env) [true; false]; List.iter (socket_fork_failure env) [Probe.Before_child; Probe.After_child]; fatal env;
  print_endline "worker ownership, readiness, cancellation, wire and process cap passed"
