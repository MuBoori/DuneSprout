(* outbound-03 Task 5: the cases of the outbound double, once. Each case says which
   calls are made and what each connection meets. [step] makes that a step of the
   double, and [peer] what the real helper connects to, or the script that stands in for
   it. Both sides then make the same calls and print the same lines, which
   test_calls.py compares.

     calls plan             the table and the cases, for the test
     calls answers SPEC     what the servers of a case send
     calls double SPEC      the case on the double
     calls real SPEC        the case on the real client

   SPEC is a JSON file: the case, the port of each listener and, for the real side,
   the operator's files. *)
open Common
module Fake = Framework_outbound_fake
module I = Framework_outbound_internal
module E = I.Endpoint
module Q = I.Request
module S = I.Status_record

(* {2 What a connection meets} *)

type answer =
  | Respond of { status : int; headers : (string * string) list; body : string }
  | Raw of string
  | Fault of Fake.fault

(* {2 The table of spec section 5}

   Matches without a wildcard, so a new constructor does not compile before it has a
   row and a counterpart. test_calls.py also reads the constructors from the
   interfaces, so none can be missing from the list below. *)

(* What the real client meets instead of a step. *)
type peer =
  | Server of { mode : string; leaf : string; trust : string; send : (string * int * int * string) option }
      (* pq_fixture_server.exe with a certificate, and what the endpoint trusts; the
         bytes, in how many pieces, the pause after each in ms, and the end *)
  | Crafted of string        (* crafted_peer.py: a ServerHello that no server sends *)
  | Openssl of string list   (* openssl s_server with these options *)
  | Closed_port of string    (* and what the endpoint trusts *)
  | Full_queue               (* a listener that accepts nothing more *)
  | Script of string         (* in place of the helper *)

let status_line = S.profile_line { handshake_ms = 5; wire_out = 100; wire_in = 200 }
let after_request script = Printf.sprintf "echo '%s'; /bin/cat > /dev/null; %s" status_line script

let sends ?(pieces = 1) ?(pause = 0) ending text =
  Server { mode = "strict"; leaf = "leaf"; trust = "root"; send = Some (text, pieces, pause, ending) }
let refused ?(mode = "strict") ?(trust = "root") leaf = Server { mode; leaf; trust; send = None }

let of_reason = function
  | S.Wrong_name -> refused "elsewhere", "a certificate for another name"
  | S.Untrusted_root -> refused "under-other", "a certificate under another root"
  | S.Issuer_algorithm -> refused "under-weak", "an ML-DSA-44 issuer"
  | S.Rsa_or_classical -> refused "under-rsa", "an RSA issuer"
  | S.Version -> Crafted "tls12", "a crafted ServerHello with TLS 1.2"
  | S.Group -> Crafted "x25519", "a crafted ServerHello with X25519"
  | S.Cipher -> Crafted "aes128", "a crafted ServerHello with AES-128"
  | S.Resumption -> Script "echo 'REFUSED resumption'; exit 1", "a script: no peer of the tests produces it"
  | S.Early_data -> Script "echo 'REFUSED early_data'; exit 1", "a script: no peer of the tests produces it"
  | S.Helper_failed -> Crafted "psk", "a crafted ServerHello that selects a key nobody offered"
  | S.Revoked -> refused ~trust:"revoking" "revoked", "a revoked certificate"
  | S.Alpn -> refused ~mode:"noalpn" "leaf", "a server without ALPN"
  | S.Peer_aborted -> Openssl ["-tls1_3"; "-groups"; "X25519"], "openssl s_server that has only X25519"
  | S.Root_validity -> Closed_port "brief-root", "a root that expires while the client runs"
  | S.Crl_stale -> Closed_port "brief-crl", "a CRL that expires while the client runs"

(* A head of 41 bytes and a body, in pieces of 11 bytes and more: test_calls.py checks
   that the body has begun. *)
let drip = "HTTP/1.1 200 OK\r\nContent-Length: 4000\r\n\r\n" ^ String.make 400 'x'

let of_fault = function
  | Fake.Connect_fails -> "Connect_fails", (Closed_port "root", "a closed port")
  | Connect_times_out -> "Connect_times_out", (Full_queue, "a listener whose queue is full")
  | Handshake_times_out -> "Handshake_times_out", (refused ~mode:"stall" "leaf", "a server that accepts and says nothing")
  | Tls_refuses reason -> "Tls_refuses " ^ S.reason_label reason, of_reason reason
  | Helper_breaks_before_request -> "Helper_breaks_before_request", (Script "kill -KILL $$", "a script that is killed")
  | Helper_breaks_after_request ->
      "Helper_breaks_after_request", (Script (after_request "kill -KILL $$"), "a script that is killed")
  | Ends_before_response -> "Ends_before_response", (sends "drop" "", "a server that hangs up without a word")
  | Silent_before_response -> "Silent_before_response", (sends "hold" "", "a server that stays silent")
  | Silent_after text -> "Silent_after", (sends "hold" text, "a server that then stays silent")
  | Ends_uncleanly_after text -> "Ends_uncleanly_after", (sends "drop" text, "a server that ends without close_notify")
  | Drips -> "Drips", (sends ~pieces:40 ~pause:50 "hold" drip, "a server that sends a few bytes at a time")

(* Without a body and a Content-Length where the interface says so. *)
let written ~head status headers body =
  let bodiless = head || status = 204 || status = 304 in
  let headers = headers @ if bodiless then [] else ["Content-Length", string_of_int (String.length body)] in
  Printf.sprintf "HTTP/1.1 %d Said\r\n%s\r\n%s" status
    (String.concat "" (List.map (fun (name, value) -> name ^ ": " ^ value ^ "\r\n") headers)) (if bodiless then "" else body)

let of_answer ?(head = false) = function
  | Respond { status; headers; body } ->
      "respond", (sends "close" (written ~head status headers body), "a server that answers")
  | Raw text -> "raw", (sends "close" text, "a server that sends these bytes")
  | Fault fault -> of_fault fault

let of_lookup = function
  | Fake.Addresses _ -> "Addresses", "the static resolver of the test seam"
  | Lookup_fails -> "Lookup_fails", "the static resolver of the test seam, without the host"
  | Lookup_hangs -> "Lookup_hangs", "the static resolver of the test seam, behind a wait"

let state_of = function
  | Server _ | Crafted _ | Openssl _ | Closed_port _ | Full_queue -> Real | Script _ -> Stand_in

let external_step = "a step of an External endpoint"

let reasons = S.[ Wrong_name; Untrusted_root; Issuer_algorithm; Rsa_or_classical; Version; Group; Cipher; Resumption;
                  Early_data; Helper_failed; Revoked; Alpn; Peer_aborted; Root_validity; Crl_stale ]
let table =
  List.map (fun answer -> let step, (peer, counterpart) = of_answer answer in { step; state = state_of peer; counterpart })
    ([Respond { status = 200; headers = []; body = "" }; Raw ""]
     @ List.map (fun fault -> Fault fault)
         (Fake.[Connect_fails; Connect_times_out; Handshake_times_out; Helper_breaks_before_request;
                Helper_breaks_after_request; Ends_before_response; Silent_before_response; Silent_after "";
                Ends_uncleanly_after ""; Drips] @ List.map (fun reason -> Fake.Tls_refuses reason) reasons))
  @ List.map (fun lookup -> let step, counterpart = of_lookup lookup in { step; state = Stand_in; counterpart })
      Fake.[Addresses []; Lookup_fails; Lookup_hangs]
  @ [{ step = external_step; state = Double_only; counterpart = "such an endpoint refuses loopback" }]

(* {2 Cases} *)

type kind = Get | Head | Keyed | Post

(* [gives]: what each call ends with, on both sides. *)
type scene = {
  endpoints : E.t list; lookups : (E.t * Fake.lookup) list;
  calls : (E.t * Q.t) list; steps : (E.t * answer) list }
type case = {
  name : string; listeners : string list; scene : (string -> int) -> scene; gives : string list;
  head : bool;     (* its requests are HEAD, which the server has to know *)
  at_once : bool   (* the calls run beside each other: the records are then compared in no order *) }

let host = "api.fixture.test"

(* Limits that nothing here reaches, unless the case names one. *)
let endpoint ?(class_ = E.Internal [Option.get (E.range "127.0.0.0/8")]) ?(host = host) ?(prefix = "/v1/") ?(body = 4096)
    ?(head = 4096) ?(headers = 32) ?(resolve = 20_000) ?(connect = 20_000) ?(handshake = 20_000) ?(idle = 20_000)
    ?(total = 60_000) ?attempts ?hops ~port name =
  Result.get_ok (E.declare ~name ~endpoint_class:class_ ~host ~port ~path_prefix:prefix
    ~methods:[E.Get; E.Head; E.Post] ~credential_headers:["x-api-key"]
    ~limits:{ max_request_body = 300_000; max_response_head = head; max_response_headers = headers; max_response_body = body }
    ~timeouts:{ resolve_ms = resolve; connect_ms = connect; handshake_ms = handshake; idle_ms = idle; total_ms = total }
    ~redirects:(match hops with None -> E.Refuse_redirects | Some max_hops -> E.Follow_declared { max_hops })
    ~retries:(match attempts with
      | None -> E.No_retries
      | Some attempts -> E.Retry { attempts; base_backoff_ms = 10; max_backoff_ms = 20; retry_statuses = [503] })
    ~max_concurrent:2 ())

let secret text = Q.Secret (Option.get (Q.secret text))
let request ?(path = "items") ?(body = "{\"n\": 1}") = function
  | Get -> Q.make ~meth:E.Get ~path ~query:["q", "a b&c"; "n", "1"] ~headers:["X-Trace", Q.Plain "t-1"; "x-api-key", secret "k-s3cret"] ()
  | Head -> Q.make ~meth:E.Head ~path ()
  | Keyed -> Q.make ~meth:E.Post ~path ~body ~idempotency_key:"key-s3cret" ()
  | Post -> Q.make ~meth:E.Post ~path ~body ~headers:["Content-Type", Q.Plain "application/json"; "Authorization", secret "b-s3cret"] ()

let respond ?(headers = []) ?(body = "") status = Respond { status; headers; body }
let ok = respond 200 ~body:"ok"

(* One endpoint. Each row: a request, what its connections meet, and how it ends. *)
let simple name ?(listener = "api") ?(lookup = []) make rows =
  { name; listeners = [listener]; at_once = false; gives = List.map (fun (_, _, gives) -> gives) rows;
    head = List.exists (fun (kind, _, _) -> kind = Head) rows;
    scene = (fun port ->
      let endpoint : E.t = make ~port:(port listener) listener in
      { endpoints = [endpoint]; lookups = List.map (fun lookup -> endpoint, lookup) lookup;
        calls = List.map (fun (kind, _, _) -> endpoint, request kind) rows;
        steps = List.concat_map (fun (_, answers, _) -> List.map (fun answer -> endpoint, answer) answers) rows }) }

let api ?class_ ?body ?head ?headers ?resolve ?connect ?handshake ?idle ?total ?attempts () ~port name =
  endpoint ?class_ ?body ?head ?headers ?resolve ?connect ?handshake ?idle ?total ?attempts ~port name

(* The same step for each kind of request; an unkeyed POST that may have been sent
   ends as unknown. *)
let safe_and_not step safe unsafe = [Get, [step], safe; Keyed, [step], safe; Post, [step], unsafe]
let sent step safe = safe_and_not step safe "outcome_unknown"
let unsent step code = safe_and_not step code code

let whole = "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok"
let part = "HTTP/1.1 200 OK\r\nContent-Length: 9\r\n\r\npart"
let chunked = "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\nX-Two: a\r\nX-Two: b\r\n\r\n4;x=y\r\nwiki\r\n5\r\npedia\r\n0\r\n\r\n"

(* A whole response of so many bytes on the wire, and the size of its body. *)
let large ?(last = "0\r\n\r\n") size =
  let chunk = "100\r\n" ^ String.make 256 'c' ^ "\r\n" in
  let head = "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\nX-Pad: " in
  let room = size - String.length head - 4 - String.length last in
  let count = room / String.length chunk in
  count * 256, fun () ->
  let text = Buffer.create size in
  Buffer.add_string text (head ^ String.make (room mod String.length chunk) 'p' ^ "\r\n\r\n");
  for _ = 1 to count do Buffer.add_string text chunk done;
  Buffer.add_string text last;
  assert (Buffer.length text = size);
  Buffer.contents text

let helper_limit = 65 * 1024 * 1024
let large_case ~planning name ends size gives =
  { name; listeners = ["api"]; gives = [gives]; head = false; at_once = false;
    scene = (fun port ->
      let endpoint = api ~body:(64 * 1024 * 1024) () ~port:(port "api") "api" in
      let text = if planning then "" else snd (large size) () in
      { endpoints = [endpoint]; lookups = []; calls = [endpoint, request Get]; steps = [endpoint, ends text] }) }

(* An endpoint's name has no underscore. *)
let named reason = String.map (fun c -> if c = '_' then '-' else c) (S.reason_label reason)
let refusals name listed =
  { name; listeners = List.map named listed; head = false; at_once = false;
    gives = List.map (function
      | S.Root_validity -> "endpoint_disabled:root_validity" | S.Crl_stale -> "endpoint_disabled:crl_stale"
      | reason -> "tls_refused:" ^ S.reason_label reason) listed;
    scene = (fun port ->
      let at = List.map (fun reason ->
        let name = named reason in
        reason, endpoint ~port:(port name) name) listed in
      { endpoints = List.map snd at; lookups = [];
        calls = List.map (fun (_, endpoint) -> endpoint, request Post) at;
        steps = List.map (fun (reason, endpoint) -> endpoint, Fault (Fake.Tls_refuses reason)) at }) }

(* Two endpoints of one origin and one of another. *)
let redirects =
  let moved status place = respond status ~headers:["Location", place] ~body:"moved" in
  { name = "redirects"; listeners = ["first"; "second"]; head = false; at_once = false;
    gives = ["200 \"ok\", 1 redirects"; "200 \"ok\", 1 redirects"; "200 \"ok\", 2 redirects"; "redirect_refused:hop_limit";
             "redirect_refused:undeclared_target"; "redirect_refused:bad_status"; "redirect_refused:not_allowed";
             "outcome_unknown"];
    scene = (fun port ->
      let first = endpoint ~hops:2 ~port:(port "first") "first" in
      let beside = endpoint ~hops:2 ~prefix:"/v2/" ~port:(port "first") "beside" in
      let second = endpoint ~hops:2 ~port:(port "second") "second" in
      let still = endpoint ~prefix:"/still/" ~port:(port "second") "still" in
      let away path = Printf.sprintf "https://%s:%d%s" host (port "second") path in
      { endpoints = [first; beside; second; still]; lookups = [];
        calls = [first, request Post; first, request Post; first, request Get; first, request Get; first, request Get;
                 first, request Get; still, request Get; first, request Post];
        steps = [
          (* The same origin: 303 becomes a GET, 307 keeps everything. *)
          first, moved 303 "/v2/next?a=1&b=x%2Fy"; beside, ok;
          first, moved 307 "/v2/next"; beside, ok;
          (* Another origin, and back: the secret is not sent again. *)
          first, moved 302 (away "/v1/b"); second, moved 302 (Printf.sprintf "https://%s:%d/v2/c" host (port "first")); beside, ok;
          first, moved 302 "/v1/again"; first, moved 302 "/v1/again"; first, moved 302 "/v1/again";
          first, moved 302 "https://elsewhere.test/v1/x";
          first, moved 300 "/v2/next";
          still, moved 302 "/still/next";
          (* A request that must not be repeated was sent, and the next hop fails. *)
          first, moved 307 (away "/v1/b"); second, Fault Fake.Ends_before_response] }) }

(* The plan uses the kind of answer and its listener, never the wire bytes.
   Avoid constructing every 65 MiB response in each concurrent driver startup. *)
let cases ~planning =
  let large_case = large_case ~planning in
  let lookup name lookups ?class_ ?resolve ?total rows = simple name ~lookup:lookups (api ?class_ ?resolve ?total ()) rows in
  let large_text = String.make 300_000 'b' in
  let extra text = whole ^ text in
  [ simple "responses" (api ()) (
      safe_and_not ok "200 \"ok\"" "200 \"ok\""
      @ [Get, [respond 500 ~body:"no" ~headers:["X-Reason", "none"; "Set-Cookie", "a=1"; "Set-Cookie", "b=2"]], "500 \"no\"";
         Get, [respond 204], "204 \"\""; Get, [respond 304 ~headers:["ETag", "\"1\""]], "304 \"\"";
         Get, [respond 200 ~headers:["Content-Encoding", "identity"] ~body:"x"], "200 \"x\"";
         Get, [respond 200 ~headers:["Content-Encoding", "gzip"] ~body:"x"], "malformed_response"]);
    simple "a response to HEAD" (api ()) [Head, [respond 200 ~headers:["X-Size", "9"] ~body:"unsent"], "200 \"\""];
    { (simple "a large request and response" (api ~body:300_000 ()) []) with
      gives = ["200 300000 bytes"];
      scene = (fun port ->
        let endpoint = api ~body:300_000 () ~port:(port "api") "api" in
        { endpoints = [endpoint]; lookups = []; calls = [endpoint, request ~body:(String.make 300_000 'r') Post];
          steps = [endpoint, respond 200 ~body:large_text] }) };
    simple "bytes as they are" (api ()) (
      sent (Raw "") "malformed_response" @ sent (Raw part) "malformed_response"
      @ sent (Raw "SMTP ready\r\n\r\n") "malformed_response" @ sent (Raw (extra "x")) "malformed_response"
      @ [Get, [Raw whole], "200 \"ok\""; Get, [Raw chunked], "200 \"wikipedia\"";
         Get, [Raw ("HTTP/1.1 100 Continue\r\n\r\n" ^ whole)], "200 \"ok\""]);
    simple "the caps of a response" (api ~body:32 ~head:256 ~headers:3 ()) [
      Get, [respond 200 ~body:(String.make 32 'b')], "200 \"" ^ String.make 32 'b' ^ "\"";
      Get, [respond 200 ~body:(String.make 33 'b')], "response_too_large";
      Get, [respond 200 ~headers:["X-Pad", String.make 256 'p']], "response_too_large";
      Get, [respond 200 ~headers:["a", "1"; "b", "2"]], "200 \"\"";
      Get, [respond 200 ~headers:["a", "1"; "b", "2"; "c", "3"]], "response_too_large";
      Post, [respond 200 ~body:(String.make 33 'b')], "outcome_unknown"];
    simple "an end before the response" (api ()) (sent (Fault Fake.Ends_before_response) "malformed_response");
    simple "an unclean end" (api ()) (
      sent (Fault (Fake.Ends_uncleanly_after part)) "malformed_response"
      @ sent (Fault (Fake.Ends_uncleanly_after whole)) "malformed_response");
    simple "silence" (api ~idle:400 ()) (
      sent (Fault Fake.Silent_before_response) "timeout:idle" @ sent (Fault (Fake.Silent_after "")) "timeout:idle"
      @ sent (Fault (Fake.Silent_after part)) "timeout:idle" @ sent (Fault (Fake.Silent_after whole)) "timeout:idle"
      @ [Get, [Fault (Fake.Silent_after (extra "x"))], "malformed_response"]);
    simple "silence until the total limit" (api ~resolve:2000 ~connect:2000 ~handshake:2000 ~idle:20_000 ~total:2000 ())
      (sent (Fault (Fake.Silent_after part)) "timeout:total");
    simple "drips" (api ~resolve:1500 ~connect:1500 ~handshake:1500 ~idle:1400 ~total:1500 ())
      [Get, [Fault Fake.Drips], "timeout:total"; Post, [Fault Fake.Drips], "outcome_unknown"];
    simple "a refused connection" (api ()) (unsent (Fault Fake.Connect_fails) "connect_failed");
    simple "a connection that times out" (api ~connect:400 ()) (unsent (Fault Fake.Connect_times_out) "timeout:connect");
    simple "a connection that lasts until the total limit" (api ~resolve:600 ~connect:600 ~handshake:600 ~total:600 ())
      [Get, [Fault Fake.Connect_times_out], "timeout:total"; Post, [Fault Fake.Connect_times_out], "timeout:total"];
    simple "connections that together last too long" (api ~resolve:1000 ~connect:1000 ~handshake:1000 ~total:2600 ~attempts:5 ())
      [Get, List.init 3 (fun _ -> Fault Fake.Connect_times_out), "timeout:total"];
    simple "a handshake that times out" (api ~handshake:500 ()) (unsent (Fault Fake.Handshake_times_out) "timeout:handshake");
    refusals "refusals of the peer" S.[Wrong_name; Untrusted_root; Issuer_algorithm; Rsa_or_classical; Version; Group; Cipher;
                                       Helper_failed; Revoked; Alpn; Peer_aborted];
    refusals "material that expires" S.[Root_validity; Crl_stale];
    refusals "refusals that no peer brings about" S.[Resumption; Early_data];
    simple "a helper that breaks before the request" (api ~attempts:2 ())
      (unsent (Fault Fake.Helper_breaks_before_request) "helper_broken");
    simple "a helper that breaks after the request" (api ~attempts:2 ())
      (sent (Fault Fake.Helper_breaks_after_request) "helper_broken");
    simple "retries" (api ~attempts:2 ()) [
      Get, [Fault Fake.Ends_before_response; ok], "200 \"ok\" after 2"; Keyed, [Fault Fake.Ends_before_response; ok], "200 \"ok\" after 2";
      Keyed, [Raw ""; ok], "200 \"ok\" after 2"; Get, [respond 503; ok], "200 \"ok\" after 2";
      Get, [respond 503; respond 503 ~body:"busy"], "503 \"busy\" after 2"; Post, [respond 503], "503 \"\"";
      Get, [Fault Fake.Ends_before_response; Fault Fake.Ends_before_response], "retry_exhausted:malformed_response";
      Get, [Fault Fake.Ends_before_response; Raw part], "retry_exhausted:malformed_response";
      Get, [Raw part], "malformed_response"; Post, [Fault Fake.Ends_before_response], "outcome_unknown"];
    simple "retries of a refused connection" (api ~attempts:3 ()) [
      Get, List.init 3 (fun _ -> Fault Fake.Connect_fails), "retry_exhausted:connect_failed"; Post, [Fault Fake.Connect_fails], "connect_failed"];
    simple "retries of a connection that times out" (api ~connect:300 ~attempts:2 ()) [
      Keyed, List.init 2 (fun _ -> Fault Fake.Connect_times_out), "retry_exhausted:timeout:connect"];
    simple "retries of a handshake that times out" (api ~handshake:400 ~attempts:2 ()) [
      Get, List.init 2 (fun _ -> Fault Fake.Handshake_times_out), "retry_exhausted:timeout:handshake"];
    (* The other limit, or both of the wrong one, would reach the total. *)
    simple "the connect limit and not the handshake's" (api ~resolve:2500 ~connect:500 ~handshake:2500 ~total:2500 ~attempts:2 ())
      [Get, List.init 2 (fun _ -> Fault Fake.Connect_times_out), "retry_exhausted:timeout:connect"];
    simple "the handshake limit and not the connect's" (api ~resolve:2500 ~connect:2500 ~handshake:500 ~total:2500 ~attempts:2 ())
      [Get, List.init 2 (fun _ -> Fault Fake.Handshake_times_out), "retry_exhausted:timeout:handshake"];
    simple "no retry of a silence" (api ~idle:400 ~attempts:2 ()) (sent (Fault (Fake.Silent_after part)) "timeout:idle");
    redirects;
    lookup "an address" [Fake.Addresses ["127.0.0.1"]] [Get, [ok], "200 \"ok\""];
    lookup "several addresses" [Fake.Addresses ["127.0.0.1"; "127.0.0.9"]] [Get, [ok], "200 \"ok\""];
    lookup "an address outside the range" [Fake.Addresses ["127.0.0.1"; "10.0.0.1"]]
      [Get, [], "address_refused:outside_declared_range"; Post, [], "address_refused:outside_declared_range"];
    lookup "loopback for an External endpoint" [Fake.Addresses ["127.0.0.1"]] ~class_:E.External [Get, [], "address_refused:loopback"];
    lookup "a lookup that fails" [Fake.Lookup_fails] [Get, [], "resolve_failed"; Post, [], "resolve_failed"];
    lookup "a lookup that hangs" [Fake.Lookup_hangs] ~resolve:300 [Get, [], "timeout:resolve"; Post, [], "timeout:resolve"];
    { name = "a lookup that hangs until the total limit"; listeners = ["api"]; head = false; at_once = false; gives = ["timeout:total"];
      scene = (fun port ->
        let endpoint = api ~resolve:500 ~connect:500 ~handshake:500 ~total:500 () ~port:(port "api") "api" in
        { endpoints = [endpoint]; lookups = [endpoint, Fake.Lookup_hangs]; calls = [endpoint, request Get]; steps = [] }) };
    { name = "calls refused before a connection"; listeners = ["api"]; head = false; at_once = false;
      gives = ["path_refused"; "header_refused"; "body_too_large"; "200 \"ok\""];
      scene = (fun port ->
        let endpoint = api () ~port:(port "api") "api" in
        { endpoints = [endpoint]; lookups = []; steps = [endpoint, ok];
          calls = List.map (fun request -> endpoint, request)
            [request ~path:"../x" Get; Q.make ~meth:E.Get ~path:"items" ~headers:["Host", Q.Plain "x"] ();
             request ~body:(String.make 300_001 'r') Post; request Get] }) };
    large_case "a response at the helper's cap" (fun text -> Raw text) helper_limit
      (Printf.sprintf "200 %d bytes" (fst (large helper_limit)));
    large_case "a response one byte beyond the helper's cap" (fun text -> Raw text) (helper_limit + 1) "malformed_response";
    (* What fits is a whole response here, so only the end of the helper tells. *)
    large_case "a whole response at the helper's cap and one byte more" (fun text -> Raw (text ^ "x")) helper_limit
      "malformed_response";
    (* A line of a chunk's size has at most 1024 bytes. The cut leaves 1023, and the last
       of them makes it too long: a cut elsewhere would give another error. *)
    { (large_case "a chunk's size that goes on across the helper's cap" (fun text -> Raw text) 0 "response_too_large") with
      scene = (fun port ->
        let endpoint = api ~body:(64 * 1024 * 1024) () ~port:(port "api") "api" in
        let text = if planning then "" else
          snd (large ~last:"" (helper_limit - 1023)) () ^ "1;" ^ String.make 40_000 'a' in
        { endpoints = [endpoint]; lookups = []; calls = [endpoint, request Get]; steps = [endpoint, Raw text] }) };
    large_case "a response beyond the helper's cap, then silence" (fun text -> Fault (Fake.Silent_after text))
      (helper_limit + 16384) "malformed_response";
    (* Equal calls and equal steps for each endpoint, because their order is open. The
       third silent call finds both places of its endpoint taken. *)
    { name = "calls at once"; listeners = ["silent"; "answers"; "again"]; head = false; at_once = true;
      gives = ["timeout:idle"; "200 \"ok\""; "200 \"ok\" after 2"; "timeout:idle"; "200 \"ok\""; "overloaded"];
      scene = (fun port ->
        let silent = api ~idle:400 () ~port:(port "silent") "silent" in
        let answers = api () ~port:(port "answers") "answers" in
        let again = api ~attempts:2 () ~port:(port "again") "again" in
        { endpoints = [silent; answers; again]; lookups = [];
          calls = [silent, request Get; answers, request Post; again, request Keyed; silent, request Get; answers, request Post;
                   silent, request Get];
          steps = [silent, Fault (Fake.Silent_after part); silent, Fault (Fake.Silent_after part); answers, ok; answers, ok;
                   again, Fault Fake.Ends_before_response; again, ok] }) };
    { name = "an External endpoint"; listeners = ["api"]; head = false; at_once = false; gives = ["200 \"ok\""; "outcome_unknown"];
      scene = (fun port ->
        let endpoint = api ~class_:E.External ~idle:400 () ~port:(port "api") "api" in
        { endpoints = [endpoint]; lookups = []; calls = [endpoint, request Get; endpoint, request Post];
          steps = [endpoint, ok; endpoint, Fault Fake.Silent_before_response] }) } ]


(* {2 What the test is told} *)

let peer_of case answer = fst (snd (of_answer ~head:case.head answer))
let is_external (endpoint, _) = E.endpoint_class endpoint = E.External

(* The rows of the table that a case is about. *)
let rows case scene =
  let steps = List.map (fun (endpoint, answer) ->
    if is_external (endpoint, answer) then external_step else fst (of_answer ~head:case.head answer)) scene.steps in
  List.sort_uniq compare (steps @ List.map (fun (_, lookup) -> fst (of_lookup lookup)) scene.lookups)

(* What the connections of one listener meet, in their order. *)
let at port scene = List.filter (fun (endpoint, _) -> E.port endpoint = port) scene.steps

(* All connections of a listener meet the same peer but for what it sends. *)
let listener case scene port name =
  let kind = function
    | Server { mode; leaf; trust; send = _ } ->
        ["kind", `String "server"; "mode", `String mode; "leaf", `String leaf; "trust", `String trust]
    | Crafted mode -> ["kind", `String "crafted"; "mode", `String mode]
    | Openssl options -> ["kind", `String "openssl"; "options", strings options]
    | Closed_port trust -> ["kind", `String "closed"; "trust", `String trust]
    | Full_queue -> ["kind", `String "full"]
    | Script text -> ["kind", `String "script"; "script", `String text] in
  let steps = at (port name) scene in
  let kinds = List.sort_uniq compare (List.map (fun (_, answer) -> kind (peer_of case answer)) steps) in
  let kind = match kinds with
    | [] -> ["kind", `String "closed"] | [kind] -> kind
    | _ -> failwith (case.name ^ ": one listener cannot be several peers") in
  `Assoc (("name", `String name) :: ("connections", `Int (List.length steps)) :: kind)

let plan () =
  let planned case =
    let port name = 1 + Option.get (List.find_index (String.equal name) case.listeners) in
    let scene = case.scene port in
    `Assoc ["name", `String case.name; "rows", strings (rows case scene); "gives", strings case.gives;
            "listeners", `List (List.map (listener case scene port) case.listeners);
            "names", `Assoc (List.map (fun endpoint ->
              E.name endpoint, `String (List.find (fun name -> port name = E.port endpoint) case.listeners)) scene.endpoints)] in
  say ["table", `List (List.map row_json table); "cases", `List (List.map planned (cases ~planning:true))]

(* {2 Both sides} *)

(* What one side has to make the calls with. *)
type side = {
  call : E.t -> Q.t -> (I.Response.t, I.Error.t) result;
  held : unit -> int  (* slots of endpoints and helpers *) }

let summary = function
  | Ok (r : I.Response.t) ->
      Printf.sprintf "%d %s%s%s" r.status (short r.body) (if r.attempts = 1 then "" else Printf.sprintf " after %d" r.attempts)
        (if r.redirects = 0 then "" else Printf.sprintf ", %d redirects" r.redirects)
  | Error error -> I.Error.code error

(* Everything of a response but [profile], whose times and sizes are those of a real
   handshake. *)
let detail = function
  | Ok (r : I.Response.t) ->
      `Assoc ["status", `Int r.status; "headers", `List (List.map (fun (name, value) -> `List [`String name; shown value]) r.headers);
              "body", shown r.body; "attempts", `Int r.attempts; "redirects", `Int r.redirects]
  | Error error -> `Assoc ["error", `String (I.Error.code error)]

let make_calls case scene side =
  let told index result more = say (["call", `Int index; "gives", `String (summary result); "result", detail result] @ more) in
  let make (endpoint, request) = side.call endpoint request in
  if case.at_once then List.iteri (fun index result -> told index result []) (Eio.Fiber.List.map make scene.calls)
  else List.iteri (fun index call -> let result = make call in told index result ["held", `Int (side.held ())]) scene.calls;
  say ["held at the end", `Int (side.held ())]

let record ~name ~meth ~target ~keyed ~headers ~body =
  let header (name, value) = `List [`String name; (match value with Q.Recorded.Plain text -> `String text | Redacted -> `Null)] in
  `Assoc ["endpoint", `String name; "method", `String (E.method_label meth); "target", `String target; "keyed", `Bool keyed;
          "headers", `List (List.map header headers); "body", shown body]

let finish case ~before scope records =
  let records = if case.at_once then List.sort compare records else records in
  say ["scope", `String scope; "records", `List records; "descriptors", `Int (Descriptors.count () - before)]

let double env case port =
  let scene = case.scene port in
  let step (endpoint, answer) = match answer with
    | Respond { status; headers; body } -> Fake.respond ~headers ~body ~status endpoint
    | Raw text -> Fake.raw text endpoint
    | Fault fault -> Fake.fail fault endpoint in
  let registry = Result.get_ok (I.Registry.make scene.endpoints) in
  let before = Descriptors.count () in
  let side client = {
    call = (fun endpoint request -> I.Client.call client I.Scope.ambient endpoint request);
    held = (fun () -> I.Client.slots_held client + I.Client.helpers_running client) } in
  let scope, calls = match Fake.with_client env ~lookups:scene.lookups registry (List.map step scene.steps)
      (fun client -> make_calls case scene (side client)) with
    | Ok ((), calls) -> "ok", calls
    | Error Fake.Not_test_environment -> "not a test environment", [] | Error Fake.Invalid_script -> "invalid script", []
    | Error (Fake.Unexpected_call name) -> "unexpected: " ^ name, []
    | Error (Fake.Steps_left names) -> "left: " ^ String.concat " " names, [] in
  finish case ~before scope (List.map (fun call -> record ~name:(Fake.name call) ~meth:(Fake.meth call) ~target:(Fake.target call)
    ~keyed:(Fake.keyed call) ~headers:(Fake.headers call) ~body:(Fake.body call)) calls)

(* The static resolver of the test seam, and in front of it the one thing that it
   cannot do. *)
let resolver scene ended =
  let looked = List.map (fun (endpoint, lookup) -> E.host endpoint, lookup) scene.lookups in
  let addresses host = match List.assoc_opt host looked with
    | None -> Some ["127.0.0.1"] | Some (Fake.Addresses addresses) -> Some addresses
    | Some (Fake.Lookup_fails | Fake.Lookup_hangs) -> None in
  let hosts = List.sort_uniq compare (List.map E.host scene.endpoints) in
  let static = Framework_outbound_testing.static_resolver
      (List.filter_map (fun host -> Option.map (fun found -> host, found) (addresses host)) hosts) in
  fun ~host ~port ->
    if List.assoc_opt host looked = Some Fake.Lookup_hangs then Eio.Promise.await ended;
    static ~host ~port

(* As Framework_outbound_testing.with_client, with a [world] that only notes. *)
let real env case port spec =
  let scene = case.scene port in
  let registry = Result.get_ok (I.Registry.make scene.endpoints) in
  let settings = Result.get_ok (Framework_outbound_startup.settings ~helper:(string "helper" spec)
      ~work_directory:(string "work" spec) ~trust_manifest:(string "trust" spec) ()) in
  let before = Descriptors.count () in
  let records = ref [] in
  (* Of the call whose fiber it is: the port and the idle waits of its connection. *)
  let connection = Eio.Fiber.create_key () in
  let here () = Option.get (Eio.Fiber.get connection) in
  Framework_outbound_testing.with_started env ~helper_sha256:(string "sha256" spec) (Some settings) registry (fun started ->
    say ["states", Framework_outbound_startup.state_json started.states];
    wait_for_go ();
    let ended, finish = Eio.Promise.create () in
    Eio.Switch.run @@ fun sw ->
    let resolver = I.Resolver.create ~sw ~max_in_flight:started.max_resolutions (resolver scene ended) in
    let jitter = I.Policy.jitter () in
    let world () = I.Client.{
      env; resolver; backoff = Eio.Time.Mono.sleep (Eio.Stdenv.mono_clock env); draw = I.Policy.draw jitter;
      limiting = (fun limit clock ->
        (match limit with Idle -> let port, waits = !(here ()) in here () := (port, waits + 1) | Resolve | Total -> ()); clock);
      connecting = (fun endpoint request ->
        here () := (E.port endpoint, 0);
        let module R = Q.Recorded in
        records := record ~name:(E.name endpoint) ~meth:(R.meth request) ~target:(R.target request) ~keyed:(R.keyed request)
          ~headers:(R.headers request) ~body:(R.body request) :: !records) } in
    (* Every idle wait but the last has ended with a read. *)
    let observer = I.Client.{ silent with finished = (fun _ ->
      let port, waits = !(here ()) in say ["closed", `Int port; "reads", `Int (max 0 (waits - 1))]) } in
    let client = I.Client.create ~sw env ~environment:Framework_core.Configuration.Test ~registry ~material:started.material
        ~executable:started.executable ~resolver ~max_helpers:started.max_helpers ~observer ~world () in
    Fun.protect ~finally:(fun () -> I.Client.close client; Eio.Promise.resolve finish ()) (fun () ->
      make_calls case scene {
        call = (fun endpoint request -> Eio.Fiber.with_binding connection (ref (0, 0)) (fun () ->
          I.Client.call client I.Scope.ambient endpoint request));
        held = (fun () -> I.Client.slots_held client + I.Client.helpers_running client) }));
  finish case ~before "ok" (List.rev !records)

(* The bytes of each connection, in files, because they can be large. *)
let answers case port spec =
  let scene = case.scene port in
  say ["answers", `Assoc (List.map (fun name ->
    name, `List (List.mapi (fun index (_, answer) -> match peer_of case answer with
      | Server { send = Some (text, pieces, pause, ending); _ } ->
          let file = Filename.concat (string "answers" spec) (Printf.sprintf "%s-%d" name index) in
          Out_channel.with_open_bin file (fun out -> output_string out text);
          `Assoc ["file", `String file; "pieces", `Int pieces; "pause", `Int pause; "ending", `String ending]
      | Server { send = None; _ } | Crafted _ | Openssl _ | Closed_port _ | Full_queue | Script _ -> `Null)
      (at (port name) scene))) case.listeners)]

let () = match Array.to_list Sys.argv with
  | [_; "plan"] -> plan ()
  | [_; side; spec] ->
      let spec = configuration spec in
      let case = List.find (fun case -> case.name = string "case" spec) (cases ~planning:false) in
      let port name = U.to_int (U.member name (U.member "ports" spec)) in
      let on_eio run = Eio_main.run (fun env ->
        say ["backend", `String (Eio.Stdenv.backend_id env)];
        run (env :> Eio_unix.Stdenv.base)) in
      (match side with
       | "answers" -> answers case port spec
       | "double" -> on_eio (fun env -> double env case port)
       | "real" -> on_eio (fun env -> real env case port spec)
       | _ -> exit 2)
  | _ -> exit 2
