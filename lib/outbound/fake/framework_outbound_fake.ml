module I = Framework_outbound_internal
module Clock = Framework_scripted.Clock
module Process = Framework_scripted.Process
module Endpoint = I.Endpoint
module Client = I.Client
module Recorded = I.Request.Recorded

type client = Client.t

(* {2 Steps} *)

type fault =
  | Connect_fails | Connect_times_out | Handshake_times_out
  | Tls_refuses of I.Status_record.reason
  | Helper_breaks_before_request | Helper_breaks_after_request
  | Ends_before_response
  | Silent_before_response
  | Silent_after of string
  | Ends_uncleanly_after of string
  | Drips

type action =
  | Response of { status : int; headers : (string * string) list; body : string }
  | Bytes of string
  | Fault of fault
type step = { endpoint : Endpoint.t; action : action }

let respond ?(headers = []) ?(body = "") ~status endpoint = { endpoint; action = Response { status; headers; body } }
let raw text endpoint = { endpoint; action = Bytes text }
let fail fault endpoint = { endpoint; action = Fault fault }

type lookup = Addresses of string list | Lookup_fails | Lookup_hangs

(* {2 Records} *)

(* An object, so that a structural dump shows nothing of the request. *)
type call = < name : string; request : Recorded.t >
type value = Recorded.value = Plain of string | Redacted

let name call = call#name
let meth call = Recorded.meth call#request
let target call = Recorded.target call#request
let keyed call = Recorded.keyed call#request
let headers call = Recorded.headers call#request
let body call = Recorded.body call#request

let pp_call out call =
  let size text = Printf.sprintf "%d bytes" (String.length text) in
  Format.fprintf out "%s %s, target %s%s%s, body %s" (name call) (Endpoint.method_label (meth call)) (size (target call))
    (if keyed call then ", idempotency key" else "")
    (match headers call with [] -> "" | headers -> ", headers " ^ String.concat " " (List.map fst headers))
    (size (body call))

(* {2 The helper of one connection} *)

let response ~meth ~status ~headers ~body =
  let bodiless = meth = Endpoint.Head || status = 204 || status = 304 in
  let length = if bodiless then [] else ["Content-Length", string_of_int (String.length body)] in
  String.concat "" (Printf.sprintf "HTTP/1.1 %d \r\n" status
                    :: List.map (fun (name, value) -> name ^ ": " ^ value ^ "\r\n") (headers @ length))
  ^ "\r\n" ^ if bodiless then "" else body

(* The beginning of a response whose body the endpoint would take. *)
let endless endpoint ~meth =
  let length = (Endpoint.limits endpoint).max_response_body in
  Printf.sprintf "HTTP/1.1 200 \r\nContent-Length: %d\r\n\r\n%s" length
    (if meth = Endpoint.Head then "" else String.make (max 0 (min 16 (length - 1))) '.')

let broken = `Signaled Sys.sigkill

(* The helper reads the connection in pieces of at most this size. *)
let relay_chunk = 16384

(* The protocol of lib/outbound_pq/native/client.c: the two material frames in,
   one status line out, and after PROFILE_OK the request in to its end, the
   response out, and how the connection ended as the exit status: 0 cleanly, 2
   uncleanly, 3 at the helper's own total limit, and 1 where the response
   crosses the cap that the engine gives as the last argument. The request is
   read and dropped, because it holds the secrets: the records come from the
   engine's description. *)
let helper clock { endpoint; action } ~meth process =
  let frame () =
    let length = Int32.to_int (String.get_int32_be (Process.read_exactly process 0 4) 0) in
    ignore (Process.read_exactly process 0 length : string) in
  let say line = Process.write process 1 (line ^ "\n") in
  let refuse line = say line; `Exited 1 in
  (* When the total limit passes on the way, [advance] raises, because the call is
     over, and nothing is reported. *)
  let limit ms line = Clock.advance clock (float_of_int ms /. 1000.); refuse line in
  (* The piece that would cross the cap is dropped, and the helper ends there. *)
  let relay text ending =
    say (I.Status_record.profile_line { handshake_ms = 0; wire_out = 0; wire_in = 0 });
    Process.drain process 0;
    let cap = int_of_string (List.nth (Process.arguments process) 9) in
    if String.length text <= cap then (Process.write process 1 text; ending ())
    else (Process.write process 1 (String.sub text 0 (cap / relay_chunk * relay_chunk)); `Exited 1) in
  let exits code () = `Exited code in
  let silent text = relay text (fun () -> Clock.silence clock ~within:Client.Total Client.Idle) in
  let timeouts = Endpoint.timeouts endpoint in
  frame (); frame ();
  match action with
  | Response { status; headers; body } -> relay (response ~meth ~status ~headers ~body) (exits 0)
  | Bytes text -> relay text (exits 0)
  | Fault Connect_fails -> refuse "FAILED connect"
  | Fault Connect_times_out -> limit timeouts.connect_ms "TIMEOUT connect"
  | Fault Handshake_times_out -> limit timeouts.handshake_ms "TIMEOUT handshake"
  | Fault (Tls_refuses reason) -> refuse ("REFUSED " ^ I.Status_record.reason_label reason)
  | Fault Helper_breaks_before_request -> broken
  | Fault Helper_breaks_after_request -> relay "" (fun () -> broken)
  | Fault Ends_before_response -> relay "" (exits 2)
  | Fault Silent_before_response -> silent ""
  | Fault (Silent_after text) -> silent text
  | Fault (Ends_uncleanly_after text) -> relay text (exits 2)
  | Fault Drips -> relay (endless endpoint ~meth) (exits 3)

(* {2 Lookups} *)

type answer = Found of string list | Fails | Hangs

(* [None] for a text that is not an address, and for none at all. *)
let answer = function
  | Lookup_fails -> Some Fails
  | Lookup_hangs -> Some Hangs
  | Addresses texts ->
      let found = List.filter_map Endpoint.parse_address texts in
      if texts <> [] && List.compare_lengths found texts = 0 then Some (Found found) else None

(* A public address, and the first two of each range: a range may begin with the
   address of a metadata service, which is always refused. *)
let candidates endpoint = match Endpoint.endpoint_class endpoint with
  | Endpoint.External -> ["\x01\x01\x01\x01"]
  | Endpoint.Internal ranges ->
      List.concat_map (fun range ->
        let first = Option.get (Endpoint.parse_address (List.hd (String.split_on_char '/' (Endpoint.range_label range)))) in
        let last = String.length first - 1 in
        [first; String.mapi (fun i byte -> if i = last then Char.chr (Char.code byte lor 1) else byte) first]) ranges

let admits address endpoint = Result.is_ok (I.Address.admit (Endpoint.endpoint_class endpoint) [address])

(* The engine tells a lookup the host and the port, and not the endpoint. *)
let some_address registry ~host ~port =
  let there = List.filter (fun endpoint -> Endpoint.host endpoint = host) (I.Registry.endpoints registry) in
  let for_all address = List.for_all (admits address) there in
  match List.find_opt for_all (List.concat_map candidates there) with
  | Some address -> Ok [address]
  | None ->
      let first = List.find (fun endpoint -> Endpoint.port endpoint = port) there in
      Ok [List.find (fun address -> admits address first) (candidates first)]

(* {2 The script} *)

let field_ok (name, value) =
  let name = String.lowercase_ascii name in
  name <> "" && String.for_all Endpoint.token_char name && name <> "content-length" && name <> "transfer-encoding"
  && String.for_all (fun c -> c = '\t' || (c >= ' ' && c <> '\127')) value

let action_ok = function
  | Response { status; headers; body } ->
      status >= 200 && status <= 599 && List.for_all field_ok headers && (body = "" || (status <> 204 && status <> 304))
  | Fault (Ends_uncleanly_after "") -> false
  | Bytes _ | Fault _ -> true

(* No key with two values. *)
let agree pairs = List.for_all (fun (key, value) -> List.assoc key pairs = value) pairs

let max_steps = 256

let script_ok registry ~lookups ~disabled steps =
  let registered = I.Registry.registered registry in
  List.compare_length_with steps max_steps <= 0
  && List.for_all (fun step -> registered step.endpoint && action_ok step.action) steps
  && List.for_all (fun (endpoint, lookup) -> registered endpoint && Option.is_some (answer lookup)) lookups
  && List.for_all (fun (endpoint, _) -> registered endpoint) disabled
  && agree (List.map (fun (endpoint, lookup) -> Endpoint.host endpoint, answer lookup) lookups)
  && agree (List.map (fun (endpoint, reason) -> Endpoint.name endpoint, reason) disabled)

(* {2 The scope} *)

type error = Not_test_environment | Invalid_script | Unexpected_call of string | Steps_left of string list

type state = {
  lock : Mutex.t;
  mutable steps : step list;
  mutable calls : call list;              (* the last first *)
  mutable unexpected : string option;     (* the first *)
  mutable broken : (exn * Printexc.raw_backtrace) option;   (* the first exception inside the double *)
}

(* A connection takes the first step of its endpoint. *)
let connection state endpoint request =
  Mutex.protect state.lock @@ fun () ->
  let name = Endpoint.name endpoint in
  state.calls <- object method name = name method request = request end :: state.calls;
  let rec take before = function
    | [] -> if state.unexpected = None then state.unexpected <- Some name; None
    | step :: rest when step.endpoint == endpoint -> state.steps <- List.rev_append before rest; Some step
    | step :: rest -> take (step :: before) rest in
  take [] state.steps

(* The engine does not always pass an exception on: a lookup that raises has
   failed for it, and a helper whose start raises is broken. *)
let note state raised trace =
  Mutex.protect state.lock (fun () -> if state.broken = None then state.broken <- Some (raised, trace))
let noting state work = try work () with
  | Eio.Cancel.Cancelled _ as cancelled -> raise cancelled
  | raised ->
      let trace = Printexc.get_raw_backtrace () in
      note state raised trace;
      Printexc.raise_with_backtrace raised trace

(* The default caps of the startup library, which are those of the process. *)
let max_resolutions = 32
let max_helpers = 64

(* What one call has of its own: a clock, and the step of its connection, which
   the engine tells just before it starts the helper. *)
let world state ~sw env registry answers () =
  let clock = Clock.create () and next = ref None in
  let played process = match !next with
    | Some (step, meth) -> helper clock step ~meth process
    | None -> broken in
  let lookup ~host ~port = noting state @@ fun () -> match List.assoc_opt host answers with
    | Some (Found addresses) -> Ok addresses
    | Some Fails -> Error ()
    | Some Hangs -> ignore (Clock.pass clock ~within:Client.Total Client.Resolve : [ `Passed | `Within ]); Error ()
    | None -> some_address registry ~host ~port in
  Client.{
    env = Eio_unix.Stdenv.override env ~process_mgr:(Process.manager ~raised:(note state) played) ~mono_clock:(Clock.mono clock);
    resolver = I.Resolver.create ~sw ~max_in_flight:max_resolutions lookup;
    backoff = Clock.advance clock; draw = (fun bound -> bound - 1);
    limiting = (fun limit _ -> Clock.mono ~limit clock);
    connecting = (fun endpoint request ->
      next := Option.map (fun step -> step, Recorded.meth request) (connection state endpoint request)) }

(* Asked when the client is closed, so nothing changes any more. *)
let outcome state result =
  let steps, calls, unexpected, broken = Mutex.protect state.lock (fun () ->
    state.steps, List.rev state.calls, state.unexpected, state.broken) in
  match broken, unexpected, steps with
  | Some (raised, trace), _, _ -> Printexc.raise_with_backtrace raised trace
  | None, Some name, _ -> Error (Unexpected_call name)
  | None, None, _ :: _ -> Error (Steps_left (List.map (fun step -> Endpoint.name step.endpoint) steps))
  | None, None, [] -> Ok (result, calls)

exception Scope_ended

let with_client env ?(lookups = []) ?(disabled = []) registry steps run =
  match Framework_core.Configuration.environment ~read:Sys.getenv_opt () with
  | Error _ | Ok (Framework_core.Configuration.Development | Framework_core.Configuration.Production) ->
      Error Not_test_environment
  | Ok Framework_core.Configuration.Test when not (script_ok registry ~lookups ~disabled steps) -> Error Invalid_script
  | Ok (Framework_core.Configuration.Test as environment) ->
      let state = { lock = Mutex.create (); steps; calls = []; unexpected = None; broken = None } in
      let answers = List.map (fun (endpoint, lookup) -> Endpoint.host endpoint, Option.get (answer lookup)) lookups in
      let disabled = List.map (fun (endpoint, reason) -> Endpoint.name endpoint, reason) disabled in
      let material name = match List.assoc_opt name disabled with
        | Some reason -> I.Material.Disabled reason
        | None -> I.Material.Ready { root = ""; root_sha256 = ""; crl = None; crl_sha256 = None } in
      let ended = ref None in
      (* The switch would wait for a lookup that hangs, so it is failed at the end,
         as an exception of [run] does. That closes the client at once, and cancels
         the lookup without an answer: a call that outlives the scope ends because
         the client did, as with a real one. *)
      match Eio.Switch.run @@ fun sw ->
        let world = world state ~sw env registry answers in
        let client = Client.create ~sw env ~environment ~registry ~material ~executable:(Some "/nonexistent/helper")
            ~resolver:(world ()).resolver ~max_helpers ~world () in
        ended := Some (run client);
        Eio.Switch.fail sw Scope_ended
      with
      | () | exception Scope_ended -> outcome state (Option.get !ended)
