type observer = { spawned : int -> unit; profile : Status_record.profile -> unit; finished : int -> unit }

let silent = { spawned = ignore; profile = ignore; finished = ignore }

(* The process-wide helper count and cap (spec S5), shared by every client
   like the resolver's resolution count: the first [create] fixes the cap,
   and a later [create] with another cap is refused. *)
let process_helpers = Atomic.make 0
let process_cap = Atomic.make 0

type limit = Resolve | Idle | Total

type world = {
  env : Eio_unix.Stdenv.base; resolver : Resolver.t; backoff : float -> unit; draw : int -> int;
  limiting : limit -> Eio.Time.Mono.ty Eio.Std.r -> Eio.Time.Mono.ty Eio.Std.r;
  connecting : Endpoint.t -> Request.Recorded.t -> unit }

(* [world] is the default one until a call puts in the one that [new_world]
   makes for it. *)
type t = {
  world : world; new_world : unit -> world; environment : Framework_core.Configuration.environment;
  registry : Registry.t; material : string -> Material.state; executable : string option;
  max_helpers : int; slots : (string * int Atomic.t) list;
  observer : observer; closed : bool Atomic.t;
  sw : Eio.Switch.t; finished : unit Eio.Promise.t;   (* resolved when [sw] finishes *)
}

let close t = Atomic.set t.closed true

(* The clock for the waits of one limit. *)
let limit_clock t limit = t.world.limiting limit (Eio.Stdenv.mono_clock t.world.env)

let create ~sw env ~environment ~registry ~material ~executable ~resolver ~max_helpers ?(observer = silent) ?world () =
  if max_helpers < 1 || max_helpers > 256 then invalid_arg "Client.create";
  if not (Atomic.compare_and_set process_cap 0 max_helpers) && Atomic.get process_cap <> max_helpers then
    invalid_arg "Client.create: the process-wide helper cap is already fixed at a different value";
  let finished, finish = Eio.Promise.create () in
  let default = { env; resolver; backoff = (fun s -> Eio.Time.Mono.sleep (Eio.Stdenv.mono_clock env) s);
                  draw = Policy.draw (Policy.jitter ()); limiting = (fun _ clock -> clock); connecting = (fun _ _ -> ()) } in
  let t = { world = default; new_world = Option.value world ~default:(fun () -> default);
            environment; registry; material; executable; max_helpers;
            slots = List.map (fun e -> Endpoint.name e, Atomic.make 0) (Registry.endpoints registry);
            observer; closed = Atomic.make false; sw; finished } in
  Eio.Switch.on_release sw (fun () -> close t; Eio.Promise.resolve finish ());
  t

let helpers_running _ = Atomic.get process_helpers
let slots_held t = List.fold_left (fun held (_, slot) -> held + Atomic.get slot) 0 t.slots

(* A slot is taken with one fetch_and_add and released exactly once, on every
   path out of [f] (return, exception or cancellation). *)
let with_slot counter cap f =
  if Atomic.fetch_and_add counter 1 >= cap then (Atomic.decr counter; Error Error.Overloaded)
  else Fun.protect ~finally:(fun () -> Atomic.decr counter) f

type attempt =
  | Success of Response_parser.response * Status_record.profile
  | Before_write of Error.t
  | After_write of Error.t * bool   (* error, whether the connection ended without one response byte *)

exception Idle

(* The helper's own argument limits and relay unit (lib/outbound_pq/native/
   client.c request_limit, response_limit and relay_chunk). *)
let request_limit = 16 * 1024 * 1024 + 65536
let response_limit = 64 * 1024 * 1024 + 1024 * 1024
let relay_chunk = 16384
let helper_environment = [| "LC_ALL=C"; "OPENSSL_CONF=/dev/null" |]
let seconds ms = float_of_int ms /. 1000.

(* How long a helper may take to exit after its output ended (E9). It closes
   stdout only by exiting, so a longer wait means [Helper_broken]. *)
let exit_wait_s = 1.0
let now_ms t = Int64.of_float (Eio.Time.now (Eio.Stdenv.clock t.world.env) *. 1000.)

(* The helper's response cap. The strict parser reads at most
   [2 * (max_head + max_body)] bytes of one response (E4: all heads share
   [max_head]; a chunked body's wire bytes stay within
   [2 * max_body + max_head]) and one more byte to see a trailing byte. The
   helper drops a whole relay chunk that would cross its cap, so one chunk
   more is allowed: the parser, not the cap, judges every response it can
   read. Never above the helper's limit; with the largest bodies that limit
   may end a response first, which still fails closed. *)
let response_cap (limits : Endpoint.limits) =
  min response_limit (2 * (limits.max_response_head + limits.max_response_body) + 1 + relay_chunk)

let refusal_error = function
  | Request.Method_not_allowed -> Error.Method_not_allowed | Request.Path_refused -> Error.Path_refused
  | Request.Header_refused -> Error.Header_refused | Request.Body_too_large -> Error.Body_too_large

(* The fixed status line, mapped. Only the clock can make startup-validated
   material fail later, so those two refusals disable the endpoint. *)
let status_result = function
  | Status_record.Profile_ok profile -> Ok profile
  | Status_record.Refused Status_record.Root_validity -> Error (Error.Endpoint_disabled Error.Root_validity)
  | Status_record.Refused Status_record.Crl_stale -> Error (Error.Endpoint_disabled Error.Crl_stale)
  | Status_record.Refused reason -> Error (Error.Tls_refused reason)
  | Status_record.Connect_timeout -> Error (Error.Timeout Error.Connect)
  | Status_record.Handshake_timeout -> Error (Error.Timeout Error.Handshake)
  | Status_record.Connect_failed -> Error Error.Connect_failed

(* Only identity, or no Content-Encoding at all, is accepted: this milestone
   decodes nothing (E3). *)
let identity_encoding headers =
  List.for_all (fun (name, value) -> name <> "content-encoding" || String.lowercase_ascii value = "identity") headers

(* How a relay that wrote PROFILE_OK ended (E6), from the helper's exit
   status: only [Complete] can finish an exchange. A helper that did not exit
   within [exit_wait_s] is broken, like one ended by a signal or with a status
   it never uses (E10). *)
let ending_error = function
  | `Still_running | `Signaled _ -> Error.Helper_broken
  | `Exited code ->
      (match Status_record.ending code with
       | Some Status_record.Deadline -> Error.Timeout Error.Total
       | Some (Status_record.Unclean_end | Status_record.Failed | Status_record.Complete) -> Error.Malformed_response
       | None -> Error.Helper_broken)

(* Whether the relay ended because the connection did. A helper that failed
   by itself (exit 1) says nothing about the connection (E12). *)
let connection_ended = function
  | `Exited code -> List.mem (Status_record.ending code) Status_record.[Some Complete; Some Unclean_end]
  | `Still_running | `Signaled _ -> false

(* [may_spawn] is asked immediately before the helper is spawned (E12). *)
let exchange t executable (ready : Material.ready) admitted ~drop_credentials ~address ~total_ms ~written ~may_spawn =
  let endpoint = Request.endpoint admitted in
  let mono = Eio.Stdenv.mono_clock t.world.env in
  let tm = Endpoint.timeouts endpoint and limits = Endpoint.limits endpoint in
  let wire = Request.wire admitted ~drop_credentials in
  let args = [executable; Address.to_text address; string_of_int (Endpoint.port endpoint); Endpoint.host endpoint;
              "http/1.1"; string_of_int tm.connect_ms; string_of_int tm.handshake_ms; string_of_int total_ms;
              string_of_int (String.length wire); string_of_int (response_cap limits)] in
  let spawned = ref None in
  (* [finished] runs after the switch below is released: by then Eio has sent
     SIGKILL to a helper still running and reaped it (eio_posix
     Process.spawn's release hook), on every path including cancellation. *)
  Fun.protect ~finally:(fun () -> Option.iter t.observer.finished !spawned) @@ fun () ->
  Eio.Switch.run @@ fun sw ->
  let start () =
    let child_in, to_child = Eio_unix.pipe sw in
    (* Every stream is a real descriptor (E9). For any other flow Eio adds a
       pipe and a copying fiber to this switch, which would then wait for the
       helper to close it before the release hook could kill the helper.

       A dedicated stdout pipe: the helper makes its end non-blocking after
       PROFILE_OK, which must never affect another description. *)
    let from_child, child_out = Eio_unix.pipe sw in
    let child =
      Eio.Path.with_open_out ~create:`Never Eio.Path.(Eio.Stdenv.fs t.world.env / "/dev/null") @@ fun discard ->
      Result.map (fun () ->
        t.world.connecting endpoint (Request.recorded admitted ~drop_credentials);
        Eio.Process.spawn ~sw (Eio.Stdenv.process_mgr t.world.env) ~executable ~stdin:child_in ~stdout:child_out
          ~stderr:discard ~env:helper_environment args) (may_spawn ()) in
    Eio.Flow.close child_in;
    Eio.Flow.close child_out;
    Result.map (fun child -> child, to_child, from_child) child in
  match start () with
  (* Eio reports only some fork and exec failures as its own [Io]. *)
  | exception (Eio.Io _ | Unix.Unix_error _) -> Before_write Error.Helper_broken
  | Error e -> Before_write e
  | Ok (child, to_child, from_child) ->
  let pid = Eio.Process.pid child in
  spawned := Some pid;
  t.observer.spawned pid;
  let input = Eio.Buf_read.of_flow ~max_size:65536 from_child in
  let status_deadline = Eio.Time.Timeout.seconds mono (seconds (tm.connect_ms + tm.handshake_ms + 1000)) in
  let frames_refused = ref false in
  let status_line () =
    (* A helper that refuses early may exit before reading its frames: its
       line is still read. *)
    (try Eio.Flow.copy_string (Material.frame ready) to_child with Eio.Io _ -> frames_refused := true);
    try Some (Eio.Buf_read.line input) with End_of_file | Eio.Buf_read.Buffer_limit_exceeded | Eio.Io _ -> None in
  match Eio.Time.Timeout.run status_deadline (fun () -> Ok (status_line ())) with
  | Error `Timeout when !frames_refused -> Before_write Error.Helper_broken
  | Error `Timeout ->
      (* The helper's own connect and handshake deadlines are earlier, so this
         helper is stopped or broken. The engine cannot know which phase it was
         in: the helper reports nothing between its start and the status line.
         The last phase before that line is named. *)
      Before_write (Error.Timeout Error.Handshake)
  | Ok None -> Before_write Error.Helper_broken
  | Ok (Some line) ->
      match Option.map status_result (Status_record.parse line) with
      | None -> Before_write Error.Helper_broken
      | Some (Error e) -> Before_write e
      | Some (Ok profile) ->
          t.observer.profile profile;
          written := true;
          match Eio.Flow.copy_string wire to_child; Eio.Flow.close to_child with
          | exception Eio.Io _ -> After_write (Error.Helper_broken, false)
          | () ->
          let seen = ref 0 in
          (* Eio's reads raise End_of_file at the end of the stream; the
             parser's source returns 0 there (E3). Every read has its own idle
             deadline. *)
          let source buf off len =
            let idle = Eio.Time.Timeout.seconds (limit_clock t Idle) (seconds tm.idle_ms) in
            match Eio.Time.Timeout.run idle (fun () ->
                    Ok (try Eio.Buf_read.ensure input 1; true with End_of_file -> false)) with
            | Error `Timeout -> raise Idle
            | Ok false -> 0
            | Ok true ->
                let available = Eio.Buf_read.peek input in
                let n = min len (Cstruct.length available) in
                Cstruct.blit_to_bytes available 0 buf off n;
                Eio.Buf_read.consume input n;
                seen := !seen + n;
                n in
          let parser_limits = Response_parser.{ max_head = limits.max_response_head;
                                                max_headers = limits.max_response_headers;
                                                max_body = limits.max_response_body } in
          (* Called only after the end of the output; on expiry the switch's
             release kills and reaps the helper (E9). *)
          let exit_status () =
            match Eio.Time.Timeout.run (Eio.Time.Timeout.seconds mono exit_wait_s)
                    (fun () -> Ok (Eio.Process.await child)) with
            | Ok (`Exited _ | `Signaled _ as status) -> status
            | Error `Timeout -> `Still_running in
          match Response_parser.read parser_limits ~head_request:(Request.meth admitted = Endpoint.Head) source with
          | exception Idle -> After_write (Error.Timeout Error.Idle, false)
          | exception Eio.Io _ -> After_write (Error.Helper_broken, false)
          | Error Response_parser.Too_large -> After_write (Error.Response_too_large, false)
          | Error Response_parser.Malformed -> After_write (Error.Malformed_response, false)
          | Error Response_parser.Truncated ->
              let status = exit_status () in
              After_write (ending_error status, !seen = 0 && connection_ended status)
          | Ok (response, pending) ->
              (* After a complete message the peer must end (close_notify, exit
                 0) within the idle deadline; any byte after it is refused. *)
              match Response_parser.finish pending with
              | exception Idle -> After_write (Error.Timeout Error.Idle, false)
              | exception Eio.Io _ -> After_write (Error.Helper_broken, false)
              | `Extra -> After_write (Error.Malformed_response, false)
              | `End ->
                  match exit_status () with
                  | `Exited 0 when identity_encoding response.headers -> Success (response, profile)
                  | `Exited 0 -> After_write (Error.Malformed_response, false)
                  | status -> After_write (ending_error status, false)

(* One call. [endpoint] is the one the caller named: its total deadline covers
   every hop, attempt and backoff, and its [max_hops] bounds the whole call.
   [eligible] and [written] decide what a failure may say about delivery, and
   both belong to the caller's request, never to a rewritten hop (E11).
   [answers] holds each host's lookup result, unjudged: every attempt admits
   it again under its own endpoint's address rule. *)
type call = {
  scope : Scope.t; origin : Endpoint.t; eligible : bool; written : bool ref;
  answers : (string * string list) list ref; started : Mtime.t;
}

(* What is left of the call's total deadline, for the helper's own copy. *)
let remaining_ms t call =
  Policy.remaining_ms ~total_ms:(Endpoint.timeouts call.origin).total_ms
    ~elapsed:(Mtime.span call.started (Eio.Time.Mono.now (Eio.Stdenv.mono_clock t.world.env)))

let stopped t = Atomic.get t.closed || Option.is_some (Eio.Switch.get_error t.sw)

(* Checked before a call and every hop start, and again immediately before
   each helper is spawned: the client is open and the scope still admits the
   endpoint (a grant may have expired meanwhile). *)
let may_start t scope endpoint =
  if stopped t then Error Error.Cancelled
  else Scope.admits scope ~environment:t.environment ~now_ms:(now_ms t) endpoint

let resolve t call endpoint =
  let host = Endpoint.host endpoint in
  match List.assoc_opt host !(call.answers) with
  | Some addresses -> Ok addresses
  | None ->
      match Resolver.resolve t.world.resolver ~clock:(limit_clock t Resolve)
              ~timeout_ms:(Endpoint.timeouts endpoint).resolve_ms ~host ~port:(Endpoint.port endpoint) with
      | Resolver.Overloaded -> Error Error.Overloaded
      | Resolver.Timed_out -> Error (Error.Timeout Error.Resolve)
      | Resolver.Failed -> Error Error.Resolve_failed
      | Resolver.Addresses addresses -> call.answers := (host, addresses) :: !(call.answers); Ok addresses

(* One attempt against one checked address. *)
let attempt t call admitted ~drop_credentials =
  let endpoint = Request.endpoint admitted in
  match t.material (Endpoint.name endpoint), t.executable with
  | Material.Disabled reason, _ -> Before_write (Error.Endpoint_disabled reason)
  | Material.Ready _, None -> Before_write (Error.Endpoint_disabled Error.Helper_refused)
  | Material.Ready ready, Some executable ->
      match resolve t call endpoint with
      | Error e -> Before_write e
      | Ok addresses ->
          match Address.admit (Endpoint.endpoint_class endpoint) addresses with
          | Error category -> Before_write (Error.Address_refused category)
          | Ok address ->
              match with_slot process_helpers t.max_helpers (fun () ->
                      Ok (exchange t executable ready admitted ~drop_credentials ~address
                            ~total_ms:(remaining_ms t call) ~written:call.written
                            ~may_spawn:(fun () -> may_start t call.scope endpoint))) with
              | Error e -> Before_write e
              | Ok outcome -> outcome

(* The checks before an endpoint is used, in order, for the caller's request
   and for every hop. *)
let admission t scope endpoint admit =
  let ( let* ) = Result.bind in
  let* () = may_start t scope endpoint in
  match t.material (Endpoint.name endpoint) with
  | Material.Disabled reason -> Error (Error.Endpoint_disabled reason)
  | Material.Ready _ ->
      let* admitted = Result.map_error refusal_error (admit ()) in
      if String.length (Request.wire admitted ~drop_credentials:false) > request_limit then Error Error.Body_too_large
      else Ok admitted

let with_endpoint_slot t endpoint f =
  with_slot (List.assoc (Endpoint.name endpoint) t.slots) (Endpoint.max_concurrent endpoint) f

(* All attempts of one hop: the last response and the attempt number. *)
let attempts t call admitted ~drop_credentials =
  let endpoint = Request.endpoint admitted in
  let rec go n =
    let failed = function
      (* The call's own deadline, whoever noticed it first. *)
      | Error.Timeout Error.Total as e -> Error e
      (* Not the attempt's own failure: the grant or the client ended. *)
      | Error.(Grant_required | Grant_refused | Cancelled) as e -> Error e
      | e -> Error (if n > 1 then Error.Retry_exhausted e else e) in
    let key, last = match attempt t call admitted ~drop_credentials with
      | Success (response, profile) -> `Status response.Response_parser.status, Ok (response, profile, n)
      | Before_write e -> `Before_write e, failed e
      | After_write (e, ended_unanswered) -> `After_write (e, ended_unanswered), failed e in
    match Policy.retry (Endpoint.retries endpoint) ~eligible:call.eligible ~attempt:n
            ~random:t.world.draw key with
    | Policy.Stop -> last
    | Policy.Retry_after_ms ms ->
        t.world.backoff (seconds ms);
        go (n + 1) in
  go 1

(* The declared endpoint a redirect response from [endpoint] names, from
   exactly one Location header. *)
let redirect_target t endpoint headers =
  match List.filter (fun (name, _) -> name = "location") headers with
  | [_, value] ->
      Option.bind (Policy.location ~base:endpoint value) (fun (l : Policy.location) ->
        match Registry.match_target t.registry ~from:endpoint ~host:l.host ~port:l.port ~path:l.path with
        | Some target when Policy.may_redirect ~from:endpoint ~target -> Some (target, l)
        | Some _ | None -> None)
  | _ -> None

let same_origin a b = Endpoint.host a = Endpoint.host b && Endpoint.port a = Endpoint.port b

(* [held] names the endpoints whose slot this call holds: a hop back to one of
   them needs no second slot. [Redirect_refused] is returned only here, after
   a complete redirect response. *)
let rec hop t call admitted ~held ~redirects ~drop_credentials =
  let endpoint = Request.endpoint admitted in
  match attempts t call admitted ~drop_credentials with
  | Error e -> Error e
  | Ok ((r : Response_parser.response), profile, attempts) ->
      if r.status < 300 || r.status > 399 || r.status = 304 then
        Ok Response.{ status = r.status; headers = r.headers; body = r.body; profile; attempts; redirects }
      else
        let refused reason = Error (Error.Redirect_refused reason) in
        match Endpoint.redirects call.origin, Endpoint.redirects endpoint with
        | Endpoint.Refuse_redirects, _ | _, Endpoint.Refuse_redirects -> refused Error.Not_allowed
        | Endpoint.Follow_declared { max_hops }, Endpoint.Follow_declared _ ->
            if not (Policy.is_redirect r.status) then refused Error.Bad_status
            else if redirects >= max_hops then refused Error.Hop_limit
            else match redirect_target t endpoint r.headers with
              | None -> refused Error.Undeclared_target
              | Some (target, _) when Request.redirect_has_body admitted ~status:r.status
                                      && not (Policy.may_send_body ~from:endpoint ~target) -> refused Error.Not_allowed
              | Some (target, l) ->
                  let name = Endpoint.name target in
                  let next admitted ~held =
                    hop t call admitted ~held ~redirects:(redirects + 1)
                      ~drop_credentials:(drop_credentials || not (same_origin endpoint target)) in
                  Result.bind (admission t call.scope target (fun () ->
                      Request.redirect admitted ~target ~path:l.path ~query:l.query ~status:r.status)) (fun admitted ->
                    if List.mem name held then next admitted ~held
                    else with_endpoint_slot t target (fun () -> next admitted ~held:(name :: held)))

let call t scope endpoint request =
  if not (Registry.registered t.registry endpoint) then Error Error.Endpoint_unknown
  else
    let t = { t with world = t.new_world () } in
    match admission t scope endpoint (fun () -> Request.admit endpoint request) with
    | Error e -> Error e
    | Ok admitted ->
        with_endpoint_slot t endpoint @@ fun () ->
        let mono = Eio.Stdenv.mono_clock t.world.env in
        let call = { scope; origin = endpoint; eligible = Request.retry_eligible admitted; written = ref false;
                     answers = ref []; started = Eio.Time.Mono.now mono } in
        let run () =
          match Eio.Time.Timeout.run (Eio.Time.Timeout.seconds (limit_clock t Total) (seconds (Endpoint.timeouts endpoint).total_ms))
                  (fun () -> Ok (hop t call admitted ~held:[Endpoint.name endpoint] ~redirects:0
                                   ~drop_credentials:false)) with
          | Ok result -> result
          | Error `Timeout -> Error (Error.Timeout Error.Total) in
        (* A call may run in a fiber that outlives the client: it ends when
           the client's switch does (E9). *)
        let result = Eio.Fiber.first run (fun () -> Eio.Promise.await t.finished; Error Error.Cancelled) in
        (* The one place that judges delivery, once [run] has ended, so a
           request sent meanwhile counts (E10): after a request that must not
           be repeated was sent, every failure but a refused redirect, which
           says that the server answered, is [Outcome_unknown] (E11). *)
        match result with
        | Ok _ | Error (Error.Redirect_refused _) -> result
        | Error _ when !(call.written) && not call.eligible -> Error Error.Outcome_unknown
        | Error _ -> result
