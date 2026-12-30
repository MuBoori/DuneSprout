(* outbound-01 Task 7: drives the call engine from one JSON instruction file
   and prints one JSON line per event: the startup states, each helper spawn,
   each reaped helper (checked here, while the probe still runs: kill(pid, 0)
   must fail with ESRCH, so the helper is neither running nor a zombie), each
   call's result or cancellation with its elapsed time, the running-helper
   count and the number of endpoint slots held right after it, and finally the
   number of host lookups, the running-helper count and the slots still held.
   A call may stop its own helper with SIGSTOP a given time after the spawn
   ("stop_after_spawn_ms") or after PROFILE_OK ("stop_after_profile_ms"): a
   stopped helper enforces none of its own deadlines, so only the engine can
   end the call (E9). "block_after_spawn_ms" holds the engine that long after
   the spawn, before it writes anything to the helper. With "outlive" the
   only call runs in a fiber outside with_client, whose callback returns once
   that call's helper has reported PROFILE_OK ("profile") or has been spawned
   ("spawn"): the client's switch finishes with the call in flight, its
   request sent or not yet sent. "outlive_count" n waits for the n-th such
   event, that is for a later attempt or hop. Files order parallel calls: a
   call with "wait_for" starts once that file exists, and "touch_after"
   creates a file once the call has ended. "resolver_mode": "system" runs the
   production client instead (Framework_outbound_bootstrap.with_client: the
   system resolver, the pinned helper digest and no observer), so neither
   spawns nor lookups are reported. "slow_lookup_ms" maps a host to the time
   its lookup takes. With "log" every call runs beside a captured scoped
   logger, as in a request handler, and the captured fields are printed.
   "measure": n (measure.py only) repeats the first call n times from
   "workers" fibers, after one unmeasured call per worker, and prints one line
   of raw figures instead of an event per spawn and call. Without "workers"
   there are as many as the process-wide helper cap that startup gives when
   the instruction file names none ("max_helpers" may be absent). *)
module I = Framework_outbound_internal
module E = I.Endpoint
module Q = I.Request
module U = Yojson.Basic.Util
module Log = Framework_core.Scoped_log

let int_or j k default = match U.member k j with `Int n -> n | _ -> default

let endpoint j =
  let int k = U.to_int (U.member k j) and str k = U.to_string (U.member k j) in
  let methods = List.map (fun m -> match U.to_string m with
    | "GET" -> E.Get | "HEAD" -> E.Head | "POST" -> E.Post | "PUT" -> E.Put | "PATCH" -> E.Patch
    | "DELETE" -> E.Delete | _ -> E.Options) (U.to_list (U.member "methods" j)) in
  let endpoint_class = match U.member "ranges" j with
    | `Null -> E.External
    | ranges -> E.Internal (List.filter_map (fun r -> E.range (U.to_string r)) (U.to_list ranges)) in
  let redirects = match U.member "max_hops" j with `Int max_hops -> E.Follow_declared { max_hops } | _ -> E.Refuse_redirects in
  let retries = match U.member "attempts" j with
    | `Int attempts -> E.Retry { attempts; base_backoff_ms = int_or j "base_backoff_ms" 10;
                                 max_backoff_ms = int_or j "max_backoff_ms" 50;
                                 retry_statuses = List.map U.to_int (U.to_list (U.member "retry_statuses" j)) }
    | _ -> E.No_retries in
  match E.declare ~name:(str "name") ~endpoint_class ~host:(str "host") ~port:(int "port") ~methods
          ~path_prefix:(str "prefix") ~credential_headers:(List.map U.to_string (U.to_list (U.member "credentials" j)))
          ~limits:E.{ max_request_body = int "max_request_body"; max_response_head = int "max_head";
                      max_response_headers = int "max_headers"; max_response_body = int "max_body" }
          ~timeouts:E.{ resolve_ms = int "resolve_ms"; connect_ms = int "connect_ms"; handshake_ms = int "handshake_ms";
                        idle_ms = int "idle_ms"; total_ms = int "total_ms" }
          ~redirects ~retries ~max_concurrent:(int "max_concurrent") () with
  | Ok e -> e
  | Error _ -> prerr_endline "invalid endpoint"; exit 3

let request j =
  let str k = U.to_string (U.member k j) in
  let meth = match str "method" with "POST" -> E.Post | "HEAD" -> E.Head | "PUT" -> E.Put | "DELETE" -> E.Delete | _ -> E.Get in
  let headers = List.map (fun h -> match U.to_list h with
    | [`String "secret"; `String n; `String v] -> n, Q.Secret (Option.get (Q.secret v))
    | [`String _; `String n; `String v] -> n, Q.Plain v
    | _ -> exit 3) (U.to_list (U.member "headers" j)) in
  Q.make ~meth ~path:(str "path") ~headers ~body:(str "body")
    ?idempotency_key:(U.to_string_option (U.member "idempotency_key" j)) ()

let reaped pid = match Unix.kill pid 0 with
  | () -> false
  | exception Unix.Unix_error (Unix.ESRCH, _, _) -> true

(* The figures of one measured call. The clock of [spawn_to_status_ms] starts
   when the spawn has returned (fork and exec are done) and stops when the
   engine has read PROFILE_OK; [call_ms] is the whole call. *)
type sample = { mutable spawned_at : Mtime.t option; mutable spawn_to_status_ms : float;
                mutable profile : I.Status_record.profile option; mutable call_ms : float }

let sample_key : sample Eio.Fiber.key = Eio.Fiber.create_key ()

let measure env client target request ~peak ~workers ~calls ~emit =
  let now () = Eio.Time.Mono.now (Eio.Stdenv.mono_clock env) in
  let ms_since start = Mtime.Span.to_float_ns (Mtime.span start (now ())) /. 1e6 in
  let one () =
    let sample = { spawned_at = None; spawn_to_status_ms = 0.; profile = None; call_ms = 0. } in
    let started = now () in
    (match Eio.Fiber.with_binding sample_key sample (fun () -> I.Client.call client I.Scope.ambient target request) with
     | Ok { status = 200; _ } -> ()
     | Ok _ -> prerr_endline "a measured call was not 200"; exit 6
     | Error e -> prerr_endline ("a measured call failed: " ^ I.Error.code e); exit 6);
    sample.call_ms <- ms_since started;
    sample in
  let parallel count =
    let left = Atomic.make count in
    let rec work done_ = if Atomic.fetch_and_add left (-1) <= 0 then done_ else work (one () :: done_) in
    List.concat (Eio.Fiber.List.map (fun () -> work []) (List.init workers (fun _ -> ()))) in
  ignore (parallel workers);
  peak := 0;
  let before = Unix.times () and started = now () in
  let samples = parallel calls in
  let wall_ms = ms_since started and after = Unix.times () in
  let row sample = match sample.profile with
    | None -> exit 6
    | Some p -> `List [`Float sample.spawn_to_status_ms; `Int p.I.Status_record.handshake_ms; `Int p.wire_out;
                       `Int p.wire_in; `Float sample.call_ms] in
  let cpu self children = `Float (1000. *. (self +. children)) in
  emit ["measured", `Assoc [
    "workers", `Int workers; "peak_helpers", `Int !peak; "wall_ms", `Float wall_ms;
    (* The reaped helpers, and the probe itself (engine and probe code). *)
    "helper_cpu_ms", cpu (after.tms_cutime -. before.tms_cutime) (after.tms_cstime -. before.tms_cstime);
    "engine_cpu_ms", cpu (after.tms_utime -. before.tms_utime) (after.tms_stime -. before.tms_stime);
    "samples", `List (List.map row samples)]]

let () =
  let spec = Yojson.Basic.from_file Sys.argv.(1) in
  let declarations = U.to_list (U.member "endpoints" spec) in
  let endpoints = List.map endpoint declarations in
  let registry = match I.Registry.make endpoints with Ok r -> r | Error _ -> exit 3 in
  let settings = match Framework_outbound_startup.settings ~helper:(U.to_string (U.member "helper" spec))
      ~work_directory:(U.to_string (U.member "work" spec)) ~trust_manifest:(U.to_string (U.member "trust" spec))
      ?max_helpers:(U.to_int_option (U.member "max_helpers" spec)) () with Ok s -> Some s | Error _ -> exit 4 in
  let resolver = List.map (fun (h, l) -> h, List.map U.to_string (U.to_list l)) (U.to_assoc (U.member "resolver" spec)) in
  let emit fields = print_endline (Yojson.Basic.to_string (`Assoc fields)); flush stdout in
  let spawned = ref [] in
  let after_spawn = ref ignore and after_profile = ref ignore in
  let outlive = U.to_string_option (U.member "outlive" spec) in
  let reached, reach = Eio.Promise.create () in
  let remaining = ref (int_or spec "outlive_count" 1) in
  let reached_point point = if outlive = Some point then begin
    decr remaining;
    if !remaining = 0 then ignore (Eio.Promise.try_resolve reach ())
  end in
  let observer = I.Client.{ spawned = (fun pid -> spawned := pid :: !spawned; emit ["spawned", `Int pid];
                                         reached_point "spawn"; !after_spawn ());
                            profile = (fun _ -> reached_point "profile"; !after_profile ());
                            finished = (fun pid -> emit ["finished", `Int pid; "reaped", `Bool (reaped pid)]) } in
  Eio_main.run @@ fun env ->
  emit ["backend", `String (Eio.Stdenv.backend_id env)];
  let measured = U.to_int_option (U.member "measure" spec) in
  let running = ref 0 and peak = ref 0 in
  let observer = if measured = None then observer else
    (* Nothing is printed while the clock runs. A call's observer runs in a
       fiber of that call, so the fiber's binding names its sample. *)
    let now () = Eio.Time.Mono.now (Eio.Stdenv.mono_clock env) in
    let sample () = Option.get (Eio.Fiber.get sample_key) in
    I.Client.{ spawned = (fun pid -> (sample ()).spawned_at <- Some (now ());
                                     spawned := pid :: !spawned; incr running; peak := max !peak !running);
               profile = (fun profile ->
                 let sample = sample () in
                 sample.spawn_to_status_ms <-
                   Mtime.Span.to_float_ns (Mtime.span (Option.get sample.spawned_at) (now ())) /. 1e6;
                 sample.profile <- Some profile);
               finished = (fun _ -> decr running) } in
  let one ~log client index call =
    let name = U.to_string (U.member "endpoint" call) in
    let target =
      if U.member "unregistered" call = `Bool true then
        (* An identical declaration that is not the registered value. *)
        endpoint (List.find (fun d -> U.to_string (U.member "name" d) = name) declarations)
      else Option.get (I.Registry.find registry name) in
    let scope = match U.member "grant" call with
      | `Null -> I.Scope.ambient
      | g -> I.Scope.Privileged.granted ~endpoints:(List.map U.to_string (U.to_list (U.member "endpoints" g)))
               ~expires_ms:(Int64.add (Int64.of_float (Unix.gettimeofday () *. 1000.))
                              (Int64.of_int (U.to_int (U.member "expires_in_ms" g)))) in
    let sleep ms = if ms > 0 then Eio.Time.sleep (Eio.Stdenv.clock env) (float_of_int ms /. 1000.) in
    sleep (int_or call "sleep_before_ms" 0);
    Option.iter (fun path -> while not (Sys.file_exists path) do sleep 10 done)
      (U.to_string_option (U.member "wait_for" call));
    if U.member "close_first" call = `Bool true then I.Client.close client;
    let wire = match U.member "show_wire" call, Q.admit target (request call) with
      | `Bool true, Ok admitted -> `String (Q.wire admitted ~drop_credentials:false)
      | _ -> `Null in
    let started = Eio.Time.Mono.now (Eio.Stdenv.mono_clock env) in
    let ended () =
      let span = Mtime.span started (Eio.Time.Mono.now (Eio.Stdenv.mono_clock env)) in
      ["elapsed_ms", `Int (int_of_float (Mtime.Span.to_float_ns span /. 1e6));
       "running", `Int (I.Client.helpers_running client); "slots", `Int (I.Client.slots_held client)] in
    let emit_result fields =
      emit (fields @ ended ());
      Option.iter (fun path -> close_out (open_out path)) (U.to_string_option (U.member "touch_after" call)) in
    let called () = match log with
      | None -> I.Client.call client scope target (request call)
      | Some sink ->
          let lifecycle = Log.Adapter.lifecycle sink ~source:Http ~trace:None in
          let logger = Log.Adapter.logger sink ~source:Http ~trace:None ~allow:(fun () -> true) in
          lifecycle Started;
          let result = I.Client.call client scope target (request call) in
          ignore (match result with Ok _ -> Log.emit logger Info Completed | Error _ -> Log.emit logger Error Refused);
          lifecycle (match result with Ok _ -> Returned | Error _ -> Failed);
          result in
    let run () = match called () with
      | Ok r -> emit_result ["call", `Int index; "ok", `Bool true; "status", `Int r.status; "body", `String r.body;
                      "profile", `String (I.Status_record.profile_line r.profile);
                      "attempts", `Int r.attempts; "redirects", `Int r.redirects; "wire", wire]
      | Error e -> emit_result ["call", `Int index; "ok", `Bool false; "error", `String (I.Error.code e); "wire", wire] in
    Eio.Switch.run @@ fun sw ->
    let stop_after key hook = match U.member key call with
      | `Int ms ->
          hook := (fun () -> Eio.Fiber.fork_daemon ~sw (fun () ->
            let pid = List.hd !spawned in
            sleep ms;
            Unix.kill pid Sys.sigstop;
            emit ["stopped", `Int pid];
            `Stop_daemon))
      | _ -> hook := ignore in
    stop_after "stop_after_spawn_ms" after_spawn;
    (match int_or call "block_after_spawn_ms" 0 with
     | 0 -> ()
     | ms -> after_spawn := fun () -> Unix.sleepf (float_of_int ms /. 1000.));
    stop_after "stop_after_profile_ms" after_profile;
    match U.member "cancel_after_ms" call with
    | `Int ms ->
        Eio.Fiber.first run (fun () -> sleep ms; emit ["call", `Int index; "cancelled", `Bool true])
    | _ -> run () in
  let calls = List.mapi (fun i c -> i, c) (U.to_list (U.member "calls" spec)) in
  let lookups = ref 0 in
  let lookup = Framework_outbound_testing.static_resolver resolver in
  let slow = match U.member "slow_lookup_ms" spec with `Assoc hosts -> hosts | _ -> [] in
  let counted ~host ~port =
    incr lookups;
    (match List.assoc_opt host slow with
     | Some (`Int ms) -> Eio.Time.sleep (Eio.Stdenv.clock env) (float_of_int ms /. 1000.)
     | _ -> ());
    lookup ~host ~port in
  let system = U.member "resolver_mode" spec = `String "system" in
  let with_client run =
    let run client states =
      emit ["states", Framework_outbound_startup.state_json states];
      run client in
    if system then Framework_outbound_bootstrap.with_client env settings registry run
    else
    Framework_outbound_testing.with_client env ~helper_sha256:(U.to_string (U.member "helper_sha256" spec)) settings
      registry ~lookup:counted ~observer run in
  let finish client =
    if not system then emit ["lookups", `Int !lookups];
    emit ["helpers_running", `Int (I.Client.helpers_running client); "slots_held", `Int (I.Client.slots_held client);
          "all_reaped", `Bool (List.for_all reaped !spawned)] in
  if Option.is_some measured then begin
    let workers = match U.to_int_option (U.member "workers" spec) with
      | Some workers -> workers
      | None -> Framework_outbound_testing.with_started env ~helper_sha256:(U.to_string (U.member "helper_sha256" spec))
                  settings registry (fun started -> started.max_helpers) in
    let call = snd (List.hd calls) in
    let target = Option.get (I.Registry.find registry (U.to_string (U.member "endpoint" call))) in
    with_client @@ fun client ->
    measure env client target (request call) ~peak ~workers ~calls:(Option.get measured) ~emit;
    finish client
  end else if Option.is_some outlive then begin
    let shared, share = Eio.Promise.create () in
    let client = Eio.Fiber.pair
      (fun () ->
        with_client (fun client -> Eio.Promise.resolve share client; Eio.Promise.await reached);
        emit ["client_finished", `Bool true])
      (fun () ->
        let client = Eio.Promise.await shared in
        List.iter (fun (i, c) -> one ~log:None client i c) calls;
        client) |> snd in
    finish client
  end else
    with_client @@ fun client ->
    let all log =
      let one (i, c) = one ~log client i c in
      if U.to_bool_option (U.member "parallel" spec) = Some true then Eio.Fiber.List.iter one calls
      else List.iter one calls in
    if U.member "log" spec = `Bool true then begin
      match Framework_test_log.with_capture ~capacity:4096 (fun sink -> all (Some sink)) with
      | Ok ((), (records, dropped)) ->
          let fields record = `Assoc (List.map (fun (k, v) -> k, `String v) record) in
          emit ["log", `List (List.map fields records); "dropped", `Int dropped]
      | Error `Invalid_capacity -> exit 5
    end else all None;
    finish client
