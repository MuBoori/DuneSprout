(* Own the deliberately small wire format; use checked access for input and
   serialize only framework-created response headers. *)

open Framework_http_internal

exception Reject of Reply.emergency

let read_headers ~head_only ~limit ~host ~allow_default_host ~max_body_bytes input =
  let[@tail_mod_cons] rec loop count bytes =
    if count > 100 then raise (Reject Too_many_headers);
    let raw = Eio.Buf_read.take_while (fun c -> c <> '\n') input in
    Eio.Buf_read.char '\n' input;
    let length = String.length raw in
    if length = 0 || raw.[length - 1] <> '\r' then raise (Reject Bad_request);
    let line = String.sub raw 0 (length - 1) in
    if count = 0 then head_only := Request_head.is_head_line line;
    if String.contains line '\r' || (count > 0 && line <> "" && (line.[0] = ' ' || line.[0] = '\t')) then
      raise (Reject Bad_request);
    if bytes + length + 1 > limit then raise (Reject Too_many_headers);
    if line = "" then [] else line :: loop (count + 1) (bytes + length + 1) in
  match Request_head.parse_framed ~host ~allow_default_host ~max_body_bytes (loop 0 0) with
  | Ok request -> request
  | Error `Bad_request -> raise (Reject Bad_request)
  | Error `Unsupported_version -> raise (Reject Unsupported_version)
  | Error `Expectation_failed -> raise (Reject Expectation_failed)
  | Error `Too_large -> raise (Reject Too_large)

let read_body_chunks ~limit ~read_size framing input emit =
  match framing with
  | Request_head.No_body | Fixed 0 -> ()
  | (Fixed _ | Chunked) ->
    let received = ref 0 in
    let rec take remaining =
      if remaining > 0 then (
        let size = min remaining read_size in
        emit (Eio.Buf_read.take size input);
        take (remaining - size)) in
    let crlf () =
      if Eio.Buf_read.take 2 input <> "\r\n" then raise (Reject Bad_request) in
    let rec chunks () =
      let line = Buffer.create 16 in
      let rec size_line () =
        let c = Eio.Buf_read.peek_char input in
        match c with
        | Some ('\r' | '\n') -> ()
        | None -> raise End_of_file
        | Some c ->
            if Buffer.length line = 16 then raise (Reject Bad_request);
            Eio.Buf_read.any_char input |> ignore;
            Buffer.add_char line c; size_line () in
      size_line ();
      let line = Buffer.contents line in
      crlf ();
      if line = "" || not (String.for_all (function '0' .. '9' | 'a' .. 'f' | 'A' .. 'F' -> true | _ -> false) line) then
        raise (Reject Bad_request);
      let size = match Int64.of_string_opt ("0x" ^ line) with
        | Some size when size >= 0L && size <= Int64.of_int (limit - !received) -> Int64.to_int size
        | _ -> raise (Reject Too_large) in
      if size = 0 then crlf () (* Trailers and chunk extensions are not supported yet. *)
      else (received := !received + size; take size; crlf (); chunks ()) in
    match framing with
     | Request_head.Fixed length -> take length
     | Chunked -> chunks ()
     | No_body -> assert false

let read_body ~limit ~read_size framing input =
  match framing with
  | Request_head.No_body | Fixed 0 -> ""
  | Fixed length when length <= read_size -> Eio.Buf_read.take length input
  | (Fixed _ | Chunked) ->
    let buffer = Buffer.create (min limit 4096) in
    read_body_chunks ~limit ~read_size framing input (Buffer.add_string buffer);
    Buffer.contents buffer

type start_error = Production_listener_disabled | Invalid_environment | Invalid_limits

let fresh_trace random =
  let bytes = Cstruct.create 16 in
  Eio.Flow.read_exact random bytes;
  match Framework_core.Trace_id.Adapter.of_bytes (Cstruct.to_string bytes) with
  | Some id -> id
  | None -> failwith "invalid trace entropy"

let reuse_requested headers =
  List.for_all (function
    | "connection", value ->
        String.split_on_char ',' value |> List.for_all (fun option ->
          String.lowercase_ascii (String.trim option) = "keep-alive")
    | "upgrade", _ -> false
    | _ -> true) headers

let next_request ~clock input =
  Eio.Buf_read.buffered_bytes input > 0 ||
  (try Eio.Time.Timeout.run_exn (Eio.Time.Timeout.seconds clock 2.) (fun () ->
     Option.is_some (Eio.Buf_read.peek_char input))
   with Eio.Time.Timeout | Eio.Io _ -> false)

let bind_loopback ~sw ~net ~port =
  let socket = Eio.Net.listen ~sw ~reuse_addr:true ~backlog:64 net
      (`Tcp (Eio.Net.Ipaddr.V4.loopback, port)) in
  let address = Eio.Net.listening_addr socket in
  match Ingress.loopback_origin address, address with
  | Some origin, `Tcp (_, actual_port) -> socket, origin, actual_port
  | _ -> failwith "invalid bound loopback address"

exception Admission_sealed

let serve_connection ~trace_random ~log_sink ~clock ~span ~max_body_bytes ~max_header_bytes
    ~keep_alive ~origin ~port ?stop app flow peer =
    let admission_open () = not (Option.exists Eio.Promise.is_resolved stop) in
    let require_admission () = if not (admission_open ()) then raise Admission_sealed in
    let next input = match stop with
      | None -> next_request ~clock input
      | Some stop -> Eio.Fiber.first (fun () -> next_request ~clock input)
          (fun () -> Eio.Promise.await stop; false) in
    let host = "127.0.0.1:" ^ string_of_int port in
    let allow_default_host = port = 80 in
    let deadline () = Mtime.add_span (Eio.Time.Mono.now clock) span in
    let expires = deadline () in
    let read_size = min 4096 max_header_bytes in
    (* A complete request can leave pipelined bytes in the reader. *)
    let input = Eio.Buf_read.of_flow ~initial_size:read_size ~max_size:max_header_bytes flow in
    let rec serve remaining expires =
      let committed = ref Reply.Close in
      let output = Output.create ~write:(fun ~claim wire ->
        let buffers = [Cstruct.of_string wire.head; Cstruct.of_string wire.body] in
        claim ();
        Eio.Flow.write flow buffers;
        committed := wire.connection) in
      let head_only = ref false and in_body = ref false in
      let trace = ref None and started = ref false in
      let log event =
        if !started then Option.iter (fun sink ->
          Framework_core.Scoped_log.Adapter.lifecycle_with_errors ~on_error:Http_error.raise_fatal
            sink ~source:Http ~trace:!trace event) log_sink in
      let handle expires () =
        require_admission ();
        trace := Option.map fresh_trace trace_random;
        started := true;
        log Started;
        Reply.with_browser_request ?trace:!trace ?log_sink ~profile:Loopback ~clock ~expires @@ fun scope ->
        let meth, target, headers, framing =
          read_headers ~head_only ~limit:max_header_bytes ~host ~allow_default_host ~max_body_bytes input in
        in_body := true;
        let ingress =
          match Contract.multipart_policy app ~meth ~target with
          | None ->
              let body = read_body ~limit:max_body_bytes ~read_size framing input in
              Ingress.make_bound ~origin ~meth ~target ~headers ~body ~peer
          | Some policy ->
              let read = read_body_chunks ~limit:max_body_bytes ~read_size framing input in
              Ingress.make_bound_multipart ~origin ~meth ~target ~headers ~peer ~policy ~read in
        let connection = if remaining > 1 && reuse_requested headers then Reply.Reuse else Reply.Close in
        require_admission ();
        Dispatch.dispatch_and_write ~connection app scope ingress output;
        if Scope.handler_failed scope then Framework_core.Scoped_log.Adapter.Failed
        else Framework_core.Scoped_log.Adapter.Returned in
      let failure error =
        if not (Output.started output) then
          try Eio.Time.Timeout.run_exn (Eio.Time.Timeout.seconds clock 0.2) (fun () ->
            Output.send output ~authorize:ignore (Reply.emergency ~head_only:!head_only error))
          with Eio.Time.Timeout | Eio.Io _ -> () in
      match (match expires with
      | None -> raise Eio.Time.Timeout
      | Some expires -> Eio.Fiber.first (handle expires)
          (fun () -> Eio.Time.Mono.sleep_until clock expires; raise Eio.Time.Timeout)) with
      | outcome ->
          log outcome;
          if !committed = Reply.Reuse && admission_open () && next input then (
            Eio.Fiber.check ();
            serve (remaining - 1) (deadline ()))
      | exception Admission_sealed -> log Cancelled
    | exception Reject error -> log Rejected; failure error
      | exception Eio.Time.Timeout -> log Timed_out; failure Timeout
      | exception Eio.Buf_read.Buffer_limit_exceeded ->
          log Rejected; failure (if !in_body then Too_large else Too_many_headers)
      | exception End_of_file -> log Rejected; failure Incomplete
      | exception Eio.Io _ -> log Disconnected
      | exception (Eio.Cancel.Cancelled _ as error) ->
          let backtrace = Printexc.get_raw_backtrace () in
          log Cancelled;
          Printexc.raise_with_backtrace error backtrace
      | exception error -> Http_error.propagate error; log Failed; failure Internal_error in
    serve (if keep_alive then 16 else 1) expires

let connection_handler ~trace_random ~log_sink ~clock ~span ~max_body_bytes ~max_header_bytes
    ~keep_alive ~origin ~port app =
  serve_connection ~trace_random ~log_sink ~clock ~span ~max_body_bytes ~max_header_bytes
    ~keep_alive ~origin ~port app

let listen ~trace_random ~log_sink ~sw ~net ~clock ~port ~span ~max_body_bytes ~max_header_bytes
    ~max_connections ~keep_alive ~on_listening app =
  let socket, origin, port = bind_loopback ~sw ~net ~port in
  let handler = connection_handler ~trace_random ~log_sink ~clock ~span ~max_body_bytes
      ~max_header_bytes ~keep_alive ~origin ~port app in
  on_listening port;
  Eio.Net.run_server ~max_connections ~on_error:Http_error.propagate socket handler

type validated_listener = {
  clock : Eio.Time.Mono.ty Eio.Time.Mono.t;
  port : int;
  span : Mtime.span;
  max_body_bytes : int;
  max_header_bytes : int;
  max_connections : int;
  keep_alive : bool;
}

let validate ~clock ?(port = 8080) ?(request_timeout = 15.) ?(max_body_bytes = 65536)
    ?(max_header_bytes = 16384) ?(max_connections = 128) ?(keep_alive = false) () =
  match Sys.getenv_opt "FRAMEWORK_ENV" with
  | None | Some "production" -> Error Production_listener_disabled
  | Some ("development" | "test") ->
      (match Mtime.Span.of_float_ns (request_timeout *. 1e9) with
       | Some span when Mtime.Span.compare span Mtime.Span.zero > 0 &&
           Option.is_some (Mtime.add_span (Eio.Time.Mono.now clock) span) &&
           port >= 0 && port <= 65535 && max_body_bytes >= 0 && max_header_bytes >= 128 && max_connections > 0 ->
           Ok {clock = (clock :> Eio.Time.Mono.ty Eio.Time.Mono.t); port; span;
               max_body_bytes; max_header_bytes; max_connections; keep_alive}
       | _ -> Error Invalid_limits)
  | Some _ -> Error Invalid_environment

let run_validated ~sw ~net ?trace_random ?log_sink ?(on_listening = fun _ -> ()) validated app =
  let {clock; port; span; max_body_bytes; max_header_bytes; max_connections; keep_alive} = validated in
  listen ~trace_random ~log_sink ~sw ~net ~clock ~port ~span ~max_body_bytes ~max_header_bytes
    ~max_connections ~keep_alive ~on_listening app

let run ~sw ~net ~clock ?port ?request_timeout ?max_body_bytes ?max_header_bytes ?max_connections ?keep_alive
    ?trace_random ?log_sink ?on_listening app =
  Result.bind (validate ~clock ?port ?request_timeout ?max_body_bytes ?max_header_bytes ?max_connections ?keep_alive ())
    (fun validated -> run_validated ~sw ~net ?trace_random ?log_sink ?on_listening validated app)

let worker_owns_application registry log_sink =
  Contract.owned_here registry && Option.fold ~none:true ~some:Framework_core.Scoped_log.Adapter.owned_here log_sink

module Multicore = struct
  type worker = First | Second
  type stdenv = <
    net : [`Generic] Eio.Net.ty Eio.Resource.t;
    clock : float Eio.Time.clock_ty Eio.Resource.t;
    mono_clock : Eio.Time.Mono.ty Eio.Resource.t
  >
  type context = {owner:Domain.id; worker:worker; stdenv:stdenv;
                  domain_manager:Eio.Domain_manager.ty Eio.Domain_manager.t}
  type application = {owner:Domain.id; http:Framework_http.Http.t;
                      log_sink:Framework_core.Scoped_log.Adapter.sink option}
  type error =
    | Unsupported_backend | Invalid_domain_budget | Application_unavailable | Invalid_environment

  let check_owner id =
    if id <> Domain.self () then invalid_arg "multicore HTTP application belongs to another domain"

  let worker (context : context) = check_owner context.owner; context.worker
  let stdenv (context : context) = check_owner context.owner; context.stdenv
  let domain_manager (context : context) = check_owner context.owner; context.domain_manager
  let application ?log_sink http = {owner=Domain.self ();http;log_sink}

  exception Stopped_before_ready
  exception Application_failed
  exception Invalid_application

  let accept_one ~sw ~permits ~stop socket handle =
    Eio.Semaphore.acquire permits;
    let parent_owns_slot = ref true in
    let release () = Eio.Semaphore.release permits in
    Fun.protect ~finally:(fun () -> if !parent_owns_slot then release ()) (fun () ->
      if not (Eio.Promise.is_resolved stop) then (
        let flow, peer = Eio.Net.accept ~sw socket in
        let parent_owns_socket = ref true in
        Fun.protect ~finally:(fun () -> if !parent_owns_socket then Eio.Flow.close flow) (fun () ->
          if not (Eio.Promise.is_resolved stop) then
            Eio.Fiber.fork ~sw (fun () ->
              (* [fork] starts this child before returning to the parent, or
                 skips it on a failed switch. Transfer both obligations here. *)
              parent_owns_socket := false;
              parent_owns_slot := false;
              Fun.protect ~finally:(fun () -> Fun.protect (fun () -> Eio.Flow.close flow) ~finally:release)
                (fun () -> handle flow peer)))))

  let run ~env ~stop ?(on_listening = fun _ -> ()) validated ~with_app =
    match Sys.getenv_opt "FRAMEWORK_ENV" with
    | Some ("development" | "test") when env#backend_id <> "posix" -> Error Unsupported_backend
    | Some ("development" | "test") when validated.max_connections < 2 -> Error Invalid_domain_budget
    | Some ("development" | "test") when Eio.Promise.is_resolved stop -> Ok ()
    | Some ("development" | "test") ->
        let {port;span;max_body_bytes;max_header_bytes;max_connections;keep_alive;clock=_} = validated in
        (* The pinned POSIX implementations of these resources are stateless.
           Each worker creates the small Caqti-compatible environment locally. *)
        let net = env#net and clock = env#clock and mono_clock = env#mono_clock
        and trace_random = env#secure_random and domain_manager = env#domain_mgr in
        let permits = Eio.Semaphore.make max_connections in
        let socket_ready, publish_socket = Eio.Promise.create () in
        let first_ready, ready_first = Eio.Promise.create () in
        let second_ready, ready_second = Eio.Promise.create () in
        let failure, report_failure = Eio.Promise.create () in
        let launch ~sw worker ready =
          Eio.Fiber.fork ~sw (fun () ->
            Eio.Domain_manager.run domain_manager (fun () ->
              let owner = Domain.self () in
              let stdenv : stdenv = object
                method net = (net :> [`Generic] Eio.Net.ty Eio.Resource.t)
                method clock = clock
                method mono_clock = mono_clock
              end in
              let context = {owner;worker;stdenv;domain_manager} in
              let factory_fiber = Effect.perform Eio.Private.Effects.Get_context in
              let active = ref true and unused = ref true in
              let run_application app =
                check_owner owner;
                check_owner app.owner;
                if Effect.perform Eio.Private.Effects.Get_context != factory_fiber ||
                   not !active || not !unused then raise Invalid_application;
                unused := false;
                if not (worker_owns_application app.http app.log_sink) then (
                  ignore (Eio.Promise.try_resolve report_failure ());
                  raise Invalid_application);
                Eio.Promise.resolve ready ();
                let socket, origin, port = Eio.Promise.await socket_ready in
                Eio.Switch.run (fun connections ->
                  let handle = serve_connection ~trace_random:(Some trace_random) ~log_sink:app.log_sink
                      ~clock:mono_clock ~span ~max_body_bytes ~max_header_bytes ~keep_alive
                      ~origin ~port ~stop app.http in
                  let rec accept () =
                    if not (Eio.Promise.is_resolved stop) then (
                      accept_one ~sw:connections ~permits ~stop socket handle;
                      accept ()) in
                  Eio.Fiber.first accept (fun () -> Eio.Promise.await stop)) in
              match Fun.protect ~finally:(fun () -> active := false)
                      (fun () -> with_app context run_application) with
              | Ok () when not !unused && Eio.Promise.is_resolved stop -> ()
              | (Ok () | Error ()) | exception Invalid_application ->
                  ignore (Eio.Promise.try_resolve report_failure ()))) in
        let result =
          try
            Eio.Switch.run (fun sw ->
              launch ~sw First ready_first;
              launch ~sw Second ready_second;
              Eio.Fiber.first
                (fun () ->
                   let ready = Eio.Fiber.first
                       (fun () -> Eio.Promise.await first_ready; Eio.Promise.await second_ready; true)
                       (fun () -> Eio.Promise.await stop; false) in
                   if not ready || Eio.Promise.is_resolved stop then raise Stopped_before_ready;
                   let socket, origin, actual_port = bind_loopback ~sw ~net ~port in
                   on_listening actual_port;
                   Eio.Promise.resolve publish_socket (socket, origin, actual_port);
                   Eio.Promise.await stop)
                (fun () -> Eio.Promise.await failure; raise Application_failed));
            Ok ()
          with
          | Stopped_before_ready -> Ok ()
          | Application_failed -> Error Application_unavailable in
        if Eio.Semaphore.get_value permits <> max_connections then
          failwith "multicore HTTP connection permit leak";
        if Eio.Promise.is_resolved failure then Error Application_unavailable else result
    | _ -> Error Invalid_environment
end

module Domains = struct
  type t = int
  let of_int n = if n >= 1 && n <= 4 then Ok n else Error Invalid_limits
  let count n = n
end

module Worker = struct
  type t = { index : int; count : int; owner : Domain.id }
  let index t = t.index
  let count t = t.count
end

type worker_error = Invalid_worker | Worker_startup_failed | Manifest_mismatch
exception Worker_refused of worker_error

module Connection_slot = struct
  type owner = Acceptor | Handler | Closing

  let abort ex bt cleanup resource =
    match cleanup resource with
    | () -> Printexc.raise_with_backtrace ex bt
    | exception cleanup ->
        let combined, bt = Eio.Exn.combine (ex, bt) (cleanup, Printexc.get_raw_backtrace ()) in
        Printexc.raise_with_backtrace combined bt

  (* The acceptor and its child run on one event loop. A fork that raises
     after scheduling its child must revoke a still-pending handover. *)
  let accept ~slots ~accept ~fork ~close ~handle =
    let owner = ref Acceptor in
    let release () = Eio.Semaphore.release slots in
    let finish flow =
      owner := Closing;
      match close flow with
      | () -> release ()
      | exception ex ->
          abort ex (Printexc.get_raw_backtrace ()) release () in
    Eio.Semaphore.acquire slots;
    match accept () with
    | exception ex ->
        abort ex (Printexc.get_raw_backtrace ()) release ()
    | flow ->
        match fork (fun () ->
          if !owner = Acceptor then (
            owner := Handler;
            match handle flow with
            | () -> finish flow
            | exception ex ->
                abort ex (Printexc.get_raw_backtrace ()) finish flow)) with
        | () -> ()
        | exception ex ->
            let bt = Printexc.get_raw_backtrace () in
            if !owner = Acceptor then abort ex bt finish flow
            else Printexc.raise_with_backtrace ex bt
end

let observe_failure report operation arg =
  match operation arg with
  | value -> value
  | exception ex ->
      let bt = Printexc.get_raw_backtrace () in
      report ex bt;
      Printexc.raise_with_backtrace ex bt

let serve_connections ~slots ~socket ~report handler =
  Eio.Switch.run ~name:"HTTP connections" @@ fun sw ->
  (* Notify the coordinator at the failing operation. Waiting for [sw] to
     finish here would leave healthy peers serving throughout local cleanup. *)
  let observe f x = observe_failure report f x in
  let accept () = Eio.Net.accept ~sw socket in
  let fork = observe (fun child -> Eio.Switch.check sw; Eio.Fiber.fork ~sw child) in
  let close = observe (fun (flow, _) -> Eio.Flow.close flow) in
  let handle = observe (fun (flow, peer) -> handler flow peer) in
  observe (fun () ->
    while true do Connection_slot.accept ~slots ~accept ~fork ~close ~handle done) ()

let worker_failure ex bt =
  match Http_error.fatal_cause ~include_break:true (ex, bt) with
  | Some cause -> cause
  | None ->
      match ex with
      | Worker_refused _ | Eio.Cancel.Cancelled _ -> ex, bt
      | _ -> Worker_refused Worker_startup_failed, Eio.Exn.empty_backtrace

let reraise (ex, bt) = Printexc.raise_with_backtrace ex bt

(* A child fiber can inherit a fiber-local binding. Checking the dynamic
   factory call itself keeps a detached handover from outliving its services. *)
type _ Effect.t += In_factory : Worker.t -> bool Effect.t

let run_worker ~index ~count ~ready ~gate ~slots ~failed ~sibling_fatal ~random validated with_worker =
  Eio.Switch.run ~name:"HTTP factory" @@ fun lifetime ->
  let worker : Worker.t = {index; count; owner = Domain.self ()} in
  let available = ref true in
  let stop ex bt =
    let ex, bt = worker_failure ex bt in
    ignore (Eio.Promise.try_resolve failed (ex, bt));
    Eio.Switch.fail ~bt lifetime ex in
  let report ex bt = match ex with
    | Eio.Cancel.Cancelled reason ->
        (* The coordinator already owns external shutdown. A cancellation
           from within the factory must also stop its peers. *)
        if Option.is_none (Eio.Switch.get_error lifetime) then (
          (* This fiber only observed cancellation. Its backtrace belongs to
             the wait. Let the sibling's switch report the originating frames.
             Remember the fatal separately in case the factory catches it. *)
          let unknown = Eio.Exn.empty_backtrace in
          match Http_error.fatal_cause ~include_break:true (reason, unknown) with
          | None -> stop reason unknown
          | Some cause ->
              ignore (Atomic.compare_and_set sibling_fatal None (Some cause));
              stop (Worker_refused Worker_startup_failed) unknown)
    | _ -> stop ex bt in
  let serve ?log_sink app =
    if Domain.self () <> worker.owner || not !available then raise (Worker_refused Invalid_worker);
    let in_factory = try Effect.perform (In_factory worker) with Effect.Unhandled _ -> false in
    if not in_factory then raise (Worker_refused Invalid_worker);
    available := false;
    observe_failure report (fun () ->
      if not (worker_owns_application app log_sink)
      then raise (Worker_refused Invalid_worker);
      Eio.Promise.resolve ready (Contract.entries app);
      let socket, origin, port = Eio.Promise.await gate in
      let handler = connection_handler ~trace_random:(Some random) ~log_sink ~clock:validated.clock
          ~span:validated.span ~max_body_bytes:validated.max_body_bytes
          ~max_header_bytes:validated.max_header_bytes ~keep_alive:validated.keep_alive ~origin ~port app in
      serve_connections ~slots ~socket ~report handler) () in
  Fun.protect ~finally:(fun () -> available := false) @@ fun () ->
  Effect.Deep.match_with (with_worker worker) serve {
    retc = Fun.id;
    exnc = (fun ex -> Printexc.raise_with_backtrace ex (Printexc.get_raw_backtrace ()));
    effc = fun (type a) (request : a Effect.t) -> match request with
      | In_factory candidate ->
          Some (fun (k : (a,unit) Effect.Deep.continuation) -> Effect.Deep.continue k (candidate == worker))
      | _ -> None
  };
  Eio.Fiber.check ();
  raise (Worker_refused Worker_startup_failed)

let run_workers_validated ~sw ~env ~domains ?(on_listening = fun _ -> ()) validated ~with_worker =
  Eio.Switch.check sw;
  let net = Eio.Stdenv.net env and mgr = Eio.Stdenv.domain_mgr env
  and random = Eio.Stdenv.secure_random env in
  let count = Domains.count domains in
  let sibling_fatal = Atomic.make None in
  let slots = Eio.Semaphore.make validated.max_connections in
  let gate, start = Eio.Promise.create () and failure, failed = Eio.Promise.create () in
  let coordinate () =
    Eio.Switch.run ~name:"HTTP workers" @@ fun local ->
    let rec initialize expected index =
      if index < count then (
        let manifest, ready = Eio.Promise.create () in
        Eio.Fiber.fork ~sw:local (fun () ->
          Eio.Domain_manager.run mgr (fun () ->
            try run_worker ~index ~count ~ready ~gate ~slots ~failed ~sibling_fatal ~random validated with_worker
            with ex -> reraise (worker_failure ex (Printexc.get_raw_backtrace ()))));
        let entries = Eio.Promise.await manifest in
        match expected with
        | Some previous when previous <> entries -> raise (Worker_refused Manifest_mismatch)
        | _ -> initialize (Some entries) (index + 1)) in
    let check_startup () =
      Eio.Switch.check sw;
      Eio.Fiber.check ();
      Option.iter reraise (Eio.Promise.peek failure) in
    initialize None 0;
    check_startup ();
    let socket, origin, port = bind_loopback ~sw:local ~net ~port:validated.port in
    check_startup ();
    on_listening port;
    check_startup ();
    Eio.Promise.resolve start (socket, origin, port);
    Eio.Fiber.await_cancel () in
  (* A caller may be in a shorter cancellation scope than the supplied switch.
     Couple both lifetimes and join every worker before leaving either scope. *)
  let done_, finish = Eio.Promise.create () in
  Eio.Fiber.fork_daemon ~sw (fun () ->
    (try Eio.Promise.await done_ with Eio.Cancel.Cancelled _ as ex ->
      ignore (Eio.Promise.try_resolve failed (ex, Printexc.get_raw_backtrace ()));
      Eio.Cancel.protect (fun () -> Eio.Promise.await done_));
    `Stop_daemon);
  Fun.protect ~finally:(fun () -> Eio.Promise.resolve finish ()) @@ fun () ->
  try Eio.Fiber.first coordinate (fun () -> reraise (Eio.Promise.await failure))
  with ex ->
    let observed = worker_failure ex (Printexc.get_raw_backtrace ()) in
    let cause = match observed with
      | (Worker_refused _ | Eio.Cancel.Cancelled _), _ ->
          Option.value ~default:observed (Atomic.get sibling_fatal)
      | _ -> observed in
    match cause with
    | Worker_refused reason, _ -> Error reason
    | cause -> reraise cause

module Assets = struct
  module Manifest = Framework_view.Asset_manifest
  module Path = Eio.Path
  module D = Framework_http_internal.Declaration
  module C = Framework_http_internal.Contract
  module R = Framework_http_internal.Reply

  type error = Missing_manifest | Invalid_manifest | Stale_manifest | Missing_asset | Invalid_artifact | Bundle_too_large
  type t = { manifest : Manifest.t; bindings : (unit -> Framework_http.Http.route) list }
  type read_error = Missing | Unsafe | Oversize

  let ( let* ) = Result.bind
  let manifest assets = assets.manifest
  let routes assets = List.map (fun bind -> bind ()) assets.bindings
  let frontend_page = R.frontend_page

  let same_file (expected : Eio.File.Stat.t) (actual : Eio.File.Stat.t) =
    expected.dev = actual.dev && expected.ino = actual.ino

  let with_directory ~missing ~unsafe path use =
    try
      let expected = Path.stat ~follow:false path in
      if expected.kind <> `Directory then Error unsafe
      else Path.with_subtree path (fun directory ->
        let opened = Path.stat ~follow:false directory in
        if opened.kind = `Directory && same_file expected opened then use directory else Error unsafe)
    with
    | Eio.Exn.Io (Eio.Fs.E (Eio.Fs.Not_found _), _) -> Error missing
    | Eio.Exn.Io _ -> Error unsafe

  let read ~root ~limit relative =
    let rec file directory = function
      | [] -> Error Unsafe
      | [segment] ->
          let path = Path.(directory / segment) in
          let expected = Path.stat ~follow:false path in
          if expected.kind <> `Regular_file || expected.nlink <> 1L then Error Unsafe
          else Path.with_open_in ~follow:false path (fun flow ->
            let opened = Eio.File.stat flow in
            if opened.kind <> `Regular_file || opened.nlink <> 1L || not (same_file expected opened) then Error Unsafe
            else
              let body = Eio.Buf_read.(take_all (of_flow ~initial_size:(min 4096 (limit + 1))
                                                       ~max_size:(limit + 1) flow)) in
              let finished = Eio.File.stat flow in
              if finished.nlink <> 1L || finished.size <> opened.size ||
                 finished.mtime <> opened.mtime || finished.ctime <> opened.ctime
              then Error Unsafe else Ok body)
      | segment :: rest ->
          with_directory ~missing:Missing ~unsafe:Unsafe Path.(directory / segment)
            (fun child -> file child rest) in
    try file root (String.split_on_char '/' relative) with
    | Eio.Buf_read.Buffer_limit_exceeded -> Error Oversize
    | Eio.Exn.Io (Eio.Fs.E (Eio.Fs.Not_found _), _) -> Error Missing
    | Eio.Exn.Io _ -> Error Unsafe

  let valid_body asset body = match Manifest.kind asset with
    | Javascript | Stylesheet -> String.is_valid_utf_8 body
    | Png -> String.starts_with ~prefix:"\137PNG\r\n\026\n" body

  let bind index asset ~matches ~reply =
    let path = Manifest.url asset and reason = "Published frontend asset" in
    let* get = D.asset ~head:false ~name:(Printf.sprintf "asset.get.%d" index) ~path ~reason in
    let* head = D.asset ~head:true ~name:(Printf.sprintf "asset.head.%d" index) ~path ~reason in
    let route declaration () =
      C.route (C.bind declaration ~prepare:(fun _ request -> Ok ((), matches request))) (fun () matched -> reply matched) in
    Ok [route get; route head]

  let snapshot ~missing root manifest =
    let rec load index remaining routes = function
      | [] -> Ok {manifest; bindings=List.rev routes}
      | asset :: rest ->
          let* body = read ~root ~limit:(min remaining (512 * 1024)) (Manifest.path asset)
            |> Result.map_error (function Missing -> missing | Unsafe -> Invalid_artifact | Oversize -> Bundle_too_large) in
          if not (valid_body asset body) then Error Invalid_artifact
          else
            let tag = Digestif.SHA256.(digest_string body |> to_hex) in
            let snapshot = R.asset_snapshot ~tag asset body in
            let matches request = Ingress.asset_not_modified request ~tag in
            let full = R.asset ~not_modified:false snapshot and unchanged = R.asset ~not_modified:true snapshot in
            let* declared = bind index asset ~matches ~reply:(fun matched -> if matched then unchanged else full)
              |> Result.map_error (fun _ -> Invalid_manifest) in
            load (index + 1) (remaining - String.length body) (List.rev_append declared routes) rest in
    load 0 (4 * 1024 * 1024) [] (Manifest.assets manifest)

  let load ~root ~mode ?static () =
    with_directory ~missing:Missing_manifest ~unsafe:Invalid_manifest root (fun root ->
      let* json = read ~root ~limit:65536 ".vite/manifest.json"
        |> Result.map_error (function Missing -> Missing_manifest | Unsafe | Oversize -> Invalid_manifest) in
      let* manifest = Manifest.vite ~mode ?static json |> Result.map_error (fun _ -> Invalid_manifest) in
      snapshot ~missing:Stale_manifest root manifest)

  let static_routes_for_inspect paths =
    let* manifest = Manifest.static paths |> Result.map_error (fun _ -> Invalid_manifest) in
    let rec declare index routes = function
      | [] -> Ok (List.rev_map (fun bind -> bind ()) routes)
      | asset :: rest ->
          let* declared = bind index asset ~matches:(fun _ -> false)
            ~reply:(fun _ -> R.text ~status:503 "Service unavailable")
            |> Result.map_error (fun _ -> Invalid_manifest) in
          declare (index + 1) (List.rev_append declared routes) rest in
    declare 0 [] (Manifest.assets manifest)

  let load_static ~root paths =
    let* manifest = Manifest.static paths |> Result.map_error (fun _ -> Invalid_manifest) in
    with_directory ~missing:Missing_asset ~unsafe:Invalid_artifact root (fun root ->
      snapshot ~missing:Missing_asset root manifest)
end

module Lifecycle = struct
  include Framework_core.Provider_plan.Make (struct
    type t = Eio.Switch.t
    let run use =
      match Eio.Switch.run use with
      | value -> value
      | exception ex ->
          let bt = Printexc.get_raw_backtrace () in
          reraise (Option.value ~default:(ex, bt) (Http_error.fatal_cause ~include_break:true (ex, bt)))

    let check = Eio.Switch.check
    let on_release sw release =
      Eio.Switch.on_release sw (fun () ->
        match release () with
        | () -> ()
        | exception ex ->
            (* Eio's default release-hook failure path supplies an empty trace. *)
            Eio.Switch.fail ~bt:(Printexc.get_raw_backtrace ()) sw ex)

    let propagate_release_error = function
      | Eio.Cancel.Cancelled _ -> true
      | ex -> Option.is_some (Http_error.fatal_cause ~include_break:true (ex, Eio.Exn.empty_backtrace))
  end)

  let route endpoint ~provider handler =
    Contract.route_with_scope endpoint (fun scope guard input ->
      match run provider (fun operation ->
        Scope.with_service scope operation (fun service -> handler service guard input)) with
      | Ok reply -> reply
      | Error _ -> Reply.text ~status:503 "Service unavailable")
end
