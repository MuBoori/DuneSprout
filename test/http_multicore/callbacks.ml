module B = Framework_http_bootstrap
module H = Framework_http.Http
module L = B.Lifecycle
module Log = Framework_core.Scoped_log

(* These are also first-class signature checks for existing core adapters. *)
let logger : Log.Adapter.sink -> source:Log.Adapter.source -> trace:Framework_core.Trace_id.t option ->
    allow:(unit -> bool) -> Log.t = Log.Adapter.logger
let lifecycle : Log.Adapter.sink -> source:Log.Adapter.source -> trace:Framework_core.Trace_id.t option ->
    Log.Adapter.lifecycle -> unit = Log.Adapter.lifecycle

let[@inline never] callback_origin error = raise error
let nested error =
  Fun.protect ignore ~finally:(fun () ->
    Fun.protect ignore ~finally:(fun () -> callback_origin error))

let aggregate error =
  (* Keep the member's trace distinct from the trace of the outer raise. *)
  let member = match nested error with
    | () -> assert false
    | exception ex -> ex, Printexc.get_raw_backtrace () in
  Fun.protect ignore ~finally:(fun () ->
    raise (Eio.Exn.Multiple [Eio.Cancel.Cancelled Out_of_memory, Eio.Exn.empty_backtrace; member]))

let expect_fatal expected f =
  match f () with
  | _ -> failwith "callback failure was suppressed"
  | exception ex ->
      let bt = Printexc.get_raw_backtrace () in
      let origin = Printexc.backtrace_slots bt |> Option.fold ~none:false ~some:(Array.exists (fun slot ->
        Printexc.Slot.name slot |> Option.fold ~none:false ~some:(String.ends_with ~suffix:".callback_origin"))) in
      if ex <> expected || not origin then
        failwith (Printf.sprintf "expected %s with callback origin, got %s\n%s"
          (Printexc.to_string expected) (Printexc.to_string ex) (Printexc.raw_backtrace_to_string bt))

let core () =
  let sink f = Log.Adapter.sink (fun _ -> f ()) in
  let emit f = Log.emit (logger (sink f) ~source:Http ~trace:None ~allow:(fun () -> true)) Info Checkpoint in
  assert (emit (fun () -> nested Exit) = Dropped);
  assert (emit Eio.Fiber.yield = Dropped);
  let cancelled = Eio.Cancel.Cancelled Exit in
  let closed = logger (sink (fun () -> assert false)) ~source:Http ~trace:None
      ~allow:(fun () -> raise cancelled) in
  (match Log.emit closed Info Checkpoint with
   | _ -> failwith "scope cancellation was suppressed"
   | exception ex when ex == cancelled -> ());
  expect_fatal Out_of_memory (fun () -> emit (fun () -> nested Out_of_memory));
  expect_fatal Stack_overflow (fun () ->
    lifecycle (sink (fun () -> callback_origin Stack_overflow)) ~source:Http ~trace:None Started)

let provider () =
  let run f =
    let resource = L.resource ~name:"callback" ~acquire:(fun ~sw:_ -> Ok ()) ~release:f in
    L.run resource ignore in
  assert (run (fun () -> aggregate Exit) = Error (L.Cleanup_failed "callback"));
  let cancelled = Eio.Cancel.Cancelled Exit in
  (match run (fun () -> raise cancelled) with
   | _ -> failwith "release cancellation was suppressed"
   | exception ex when ex == cancelled -> ());
  expect_fatal Out_of_memory (fun () -> run (fun () -> nested Out_of_memory));
  expect_fatal Stack_overflow (fun () -> run (fun () -> aggregate Stack_overflow));
  let released = ref false in
  let first = L.resource ~name:"first" ~acquire:(fun ~sw:_ -> Ok ()) ~release:(fun () -> released := true) in
  let plan = L.bind first (fun () ->
    L.resource ~name:"second" ~acquire:(fun ~sw:_ -> Ok ()) ~release:(fun () -> nested Out_of_memory)) in
  expect_fatal Out_of_memory (fun () -> L.run plan (fun () -> raise Exit));
  assert !released

let worker env source =
  let fatal = if source = "provider" then Stack_overflow else Out_of_memory in
  let ready, notify = Eio.Promise.create () and port = ref 0 in
  let cleaned = Atomic.make 0 and released = Atomic.make 0 in
  let with_worker _ (serve : ?log_sink:Log.Adapter.sink -> H.t -> unit) =
    Printexc.record_backtrace true;
    let service = ref None and retained_logger = ref None in
    let sink = Log.Adapter.sink (fun record ->
      let fields = Log.fields record in
      if (source = "sink" && List.mem_assoc "marker" fields) ||
         (source = "lifecycle" && List.assoc "event" fields = "started")
      then aggregate fatal) in
    let release _ =
      assert (H.call_request (Option.get !service) () = Error H.Closed);
      Atomic.incr released;
      if source = "provider" then aggregate fatal in
    let provider = L.resource ~name:"probe" ~acquire:(fun ~sw:_ -> Ok Fun.id) ~release in
    let endpoint = Result.get_ok (H.public_get ~name:"probe" ~reason:"Callback failure fixture"
        ~path:(Result.get_ok (Framework_core.Safe_url.of_string "/probe"))) in
    let route = L.route endpoint ~provider (fun active () () ->
      service := Some active;
      assert (H.call_request active () = Ok ());
      let log = Option.get (H.request_logger ()) in
      retained_logger := Some log;
      ignore (Log.emit log Info Checkpoint);
      H.text "unexpected") in
    Fun.protect (fun () -> serve ~log_sink:sink (Result.get_ok (H.create [route])))
      ~finally:(fun () ->
        Option.iter (fun log -> assert (Log.emit log Info Checkpoint = Closed)) !retained_logger;
        Atomic.incr cleaned) in
  let addr port = `Tcp (Eio.Net.Ipaddr.V4.loopback,port) in
  let net = Eio.Stdenv.net env in
  let run () = Eio.Switch.run @@ fun sw ->
    let config = Result.get_ok (B.validate ~clock:(Eio.Stdenv.mono_clock env) ~port:0 ()) in
    B.run_workers_validated ~sw ~env ~domains:(Result.get_ok (B.Domains.of_int 2))
      ~on_listening:(fun p -> port := p; Eio.Promise.resolve notify p) config ~with_worker in
  Eio.Fiber.both (fun () -> expect_fatal fatal run)
    (fun () -> Eio.Switch.run @@ fun sw ->
      let p = Eio.Promise.await ready in
      let flow = Eio.Net.connect ~sw net (addr p) in
      let receive () =
        Eio.Flow.copy_string (Printf.sprintf "GET /probe HTTP/1.1\r\nHost: 127.0.0.1:%d\r\n\r\n" p) flow;
        let input = Eio.Buf_read.of_flow ~max_size:4096 flow in
        if Eio.Buf_read.peek_char input <> None then
          failwith ("unexpected HTTP reply after fatal " ^ source ^ " callback: " ^ Eio.Buf_read.line input) in
      (* A Started callback can close the socket while the request is unread. *)
      try receive () with Eio.Io (Eio.Net.E (Connection_reset _), _) when source = "lifecycle" -> ());
  assert (Atomic.get cleaned = 2 && Atomic.get released = (if source = "lifecycle" then 0 else 1));
  Eio.Switch.run (fun sw -> ignore (Eio.Net.listen ~sw ~reuse_addr:true ~backlog:1 net (addr !port)))

let () =
  Unix.putenv "FRAMEWORK_ENV" "test";
  Printexc.record_backtrace true;
  Eio_main.run @@ fun env ->
  Eio.Time.with_timeout_exn (Eio.Stdenv.clock env) 5. @@ fun () ->
  match Sys.argv.(1) with
  | "core" -> core ()
  | "release" -> provider ()
  | ("sink" | "lifecycle" | "provider") as source -> worker env source
  | _ -> assert false
