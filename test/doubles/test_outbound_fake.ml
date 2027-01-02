(* outbound-03 Task 3: the double of the outbound client. Everything goes through
   its interface and the production type of a client. The limits are 20 s and more,
   and no test waits for one in real time. *)
module Fake = Framework_outbound_fake
module I = Framework_outbound_internal
module E = I.Endpoint
module Q = I.Request
module Er = I.Error
module S = I.Status_record
module Fiber = Eio.Fiber

let times = 50
let strings = Alcotest.(check (list string))
let text = Alcotest.(check string)
let open_descriptors = Descriptors.count

let limits ?(body = 4096) ?(head = 4096) ?(headers = 32) () =
  E.{ max_request_body = 4096; max_response_head = head; max_response_headers = headers; max_response_body = body }
let internal ranges = E.Internal (List.map (fun range -> Option.get (E.range range)) ranges)
let retry ?(backoff = 20_000) ?(statuses = []) attempts =
  E.Retry { attempts; base_backoff_ms = backoff; max_backoff_ms = backoff; retry_statuses = statuses }

let endpoint ?(endpoint_class = E.External) ?(host = "api.double.test") ?(port = 443) ?(prefix = "/")
    ?(limits = limits ()) ?(resolve = 10_000) ?(connect = 10_000) ?(handshake = 10_000) ?(idle = 30_000) ?(total = 90_000)
    ?(retries = E.No_retries) ?hops ?(max_concurrent = 8) name =
  Result.get_ok (E.declare ~name ~endpoint_class ~host ~port ~path_prefix:prefix
    ~methods:[E.Get; E.Head; E.Post; E.Delete] ~limits
    ~timeouts:{ resolve_ms = resolve; connect_ms = connect; handshake_ms = handshake; idle_ms = idle; total_ms = total }
    ~redirects:(match hops with None -> E.Refuse_redirects | Some max_hops -> E.Follow_declared { max_hops })
    ~retries ~max_concurrent ())

let registry endpoints = Result.get_ok (I.Registry.make endpoints)

let error_text = function
  | Fake.Not_test_environment -> "not a test environment" | Fake.Invalid_script -> "invalid script"
  | Fake.Unexpected_call name -> "unexpected: " ^ name
  | Fake.Steps_left names -> "left: " ^ String.concat " " names

(* The result of the scope, or the text of its error. *)
let scope env ?lookups ?disabled endpoints steps run =
  Result.map_error error_text (Fake.with_client env ?lookups ?disabled (registry endpoints) steps run)
let good = function Ok value -> value | Error error -> Alcotest.fail error

type kind = Get | Keyed | Post | Head
let request ?(path = "") = function
  | Get -> Q.make ~meth:E.Get ~path ()
  | Head -> Q.make ~meth:E.Head ~path ()
  | Keyed -> Q.make ~meth:E.Post ~path ~body:"{}" ~idempotency_key:"key-1" ()
  | Post -> Q.make ~meth:E.Post ~path ~body:"{}" ()

let show = function
  | Ok (r : I.Response.t) ->
      Printf.sprintf "%d %S%s%s" r.status r.body (if r.attempts = 1 then "" else Printf.sprintf " after %d" r.attempts)
        (if r.redirects = 0 then "" else Printf.sprintf ", %d redirects" r.redirects)
  | Error error -> Er.code error
let call ?(kind = Get) ?(within = I.Scope.ambient) client endpoint = I.Client.call client within endpoint (request kind)
let shown ?kind ?within client endpoint = show (call ?kind ?within client endpoint)

(* One call: its result, the endpoints of the connections, and the error of the scope. *)
let one env ?lookups ?disabled ?(others = []) ?kind ?within endpoint steps =
  let result = ref "" in
  match scope env ?lookups ?disabled (endpoint :: others) steps (fun client -> result := shown ?kind ?within client endpoint) with
  | Ok ((), calls) -> !result :: List.map Fake.name calls
  | Error error -> [!result; error]

(* The same each time, and no descriptor or lookup is left. *)
let each name expected run =
  let before = open_descriptors () in
  for n = 1 to times do strings (Printf.sprintf "%s, time %d" name n) expected (run ()) done;
  Alcotest.(check int) (name ^ ": descriptors") before (open_descriptors ());
  Alcotest.(check int) (name ^ ": lookups") 0 (I.Resolver.in_flight ())

let head = "HTTP/1.1 200 OK\r\n"
let whole = head ^ "Content-Length: 2\r\n\r\nok"
let part = head ^ "Content-Length: 9\r\n\r\npart"
let respond ?headers ?body status endpoint = Fake.respond ?headers ?body ~status endpoint
let ok = respond 200 ~body:"ok"

(* {2 Steps} *)

(* What a caller gets for each step: with a request that may be repeated, and with
   one that may not. [again] says whether a declared retry follows. The function
   without a wildcard makes a new fault fail to compile here. *)
let of_fault = function
  | Fake.Connect_fails -> "connect_failed", "connect_failed", true
  | Connect_times_out -> "timeout:connect", "timeout:connect", true
  | Handshake_times_out -> "timeout:handshake", "timeout:handshake", true
  | Tls_refuses (S.Root_validity | S.Crl_stale as reason) ->
      let code = "endpoint_disabled:" ^ S.reason_label reason in code, code, false
  | Tls_refuses reason -> let code = "tls_refused:" ^ S.reason_label reason in code, code, reason = S.Helper_failed
  | Helper_breaks_before_request -> "helper_broken", "helper_broken", false
  | Helper_breaks_after_request -> "helper_broken", "outcome_unknown", false
  | Ends_before_response -> "malformed_response", "outcome_unknown", true
  | Silent_before_response | Silent_after _ -> "timeout:idle", "outcome_unknown", false
  | Ends_uncleanly_after _ -> "malformed_response", "outcome_unknown", false
  | Drips -> "timeout:total", "outcome_unknown", false

let reasons = S.[ Wrong_name; Untrusted_root; Issuer_algorithm; Rsa_or_classical; Version; Group; Cipher; Resumption;
                  Early_data; Helper_failed; Revoked; Alpn; Peer_aborted; Root_validity; Crl_stale ]
let reason_number = function
  | S.Wrong_name -> 0 | S.Untrusted_root -> 1 | S.Issuer_algorithm -> 2 | S.Rsa_or_classical -> 3 | S.Version -> 4
  | S.Group -> 5 | S.Cipher -> 6 | S.Resumption -> 7 | S.Early_data -> 8 | S.Helper_failed -> 9 | S.Revoked -> 10
  | S.Alpn -> 11 | S.Peer_aborted -> 12 | S.Root_validity -> 13 | S.Crl_stale -> 14

let faults = Fake.[
  "connect fails", Connect_fails; "connect times out", Connect_times_out; "handshake times out", Handshake_times_out;
  "helper breaks before", Helper_breaks_before_request; "helper breaks after", Helper_breaks_after_request;
  "ends before", Ends_before_response; "silent before", Silent_before_response; "silent after nothing", Silent_after "";
  "silent after a part", Silent_after part; "silent after a response", Silent_after whole;
  "ends uncleanly after a part", Ends_uncleanly_after part; "ends uncleanly after a response", Ends_uncleanly_after whole;
  "drips", Drips ] @ List.map (fun reason -> "refuses " ^ S.reason_label reason, Fake.Tls_refuses reason) reasons

let steps = List.map (fun (name, fault) -> name, Fake.fail fault, of_fault fault) faults @ [
  "a clean end without a byte", Fake.raw "", ("malformed_response", "outcome_unknown", true);
  "no HTTP", Fake.raw "SMTP ready\r\n\r\n", ("malformed_response", "outcome_unknown", false);
  "a cut response", Fake.raw part, ("malformed_response", "outcome_unknown", false);
  "a byte too many", Fake.raw (whole ^ "x"), ("malformed_response", "outcome_unknown", false);
  "a byte too many, then silence", Fake.fail (Fake.Silent_after (whole ^ "x")), ("malformed_response", "outcome_unknown", false);
  "raw", Fake.raw whole, ("200 \"ok\"", "200 \"ok\"", false);
  "an encoding", respond 200 ~headers:["Content-Encoding", "gzip"] ~body:"x",
    ("malformed_response", "outcome_unknown", false);
  "a status", respond 500 ~body:"no", ("500 \"no\"", "500 \"no\"", false);
  "a declared status", respond 503 ~body:"", ("503 \"\"", "503 \"\"", true) ]

let test_steps env =
  Alcotest.(check (list int)) "every reason" (List.init 15 Fun.id) (List.map reason_number reasons);
  let api = endpoint "api" and again = endpoint ~retries:(retry ~statuses:[503] 2) "api" in
  List.iter (fun (name, step, (safe, unsafe, repeats)) ->
    let check what expected = strings (name ^ ", " ^ what) expected in
    check "GET" [safe; "api"] (one env api [step api]);
    check "keyed" [safe; "api"] (one env ~kind:Keyed api [step api]);
    check "unkeyed" [unsafe; "api"] (one env ~kind:Post api [step api]);
    let retried = if repeats then ["200 \"ok\" after 2"; "api"; "api"] else [safe; "left: api"] in
    check "GET with retries" retried (one env again [step again; ok again]);
    check "keyed with retries" retried (one env ~kind:Keyed again [step again; ok again]);
    check "unkeyed with retries" [unsafe; "left: api"] (one env ~kind:Post again [step again; ok again]);
    if repeats && name <> "a declared status" then
      check "until the last" ["retry_exhausted:" ^ safe; "api"; "api"] (one env again [step again; step again])) steps

let test_respond env =
  let answer ?kind ?(limits = limits ()) make =
    let api = endpoint ~limits "api" in
    match fst (good (scope env [api] [make api] (fun client -> call ?kind client api))) with
    | Ok r -> show (Ok r) :: List.map (fun (name, value) -> name ^ "=" ^ value) r.headers
    | Error error -> [Er.code error] in
  strings "a body" ["201 \"made\""; "x-one=1"; "x-two=a b"; "content-length=4"]
    (answer (respond 201 ~headers:["X-One", "1"; "X-Two", "a b"] ~body:"made"));
  strings "none" ["200 \"\""; "content-length=0"] (answer (respond 200));
  strings "HEAD" ["200 \"\""; "x-one=1"] (answer ~kind:Head (respond 200 ~headers:["x-one", "1"] ~body:"unsent"));
  List.iter (fun status ->
    strings (string_of_int status) [string_of_int status ^ " \"\""; "etag=e"]
      (answer (respond status ~headers:["ETag", "e"]))) [204; 304];
  strings "the last status" ["599 \"\""; "content-length=0"] (answer (respond 599));
  let large = String.make 300_000 'l' in
  strings "larger than a pipe" [Printf.sprintf "200 %S" large; "content-length=300000"]
    (answer ~limits:(limits ~body:300_000 ()) (respond 200 ~body:large));
  let refused name limits make = strings name ["response_too_large"] (answer ~limits make) in
  refused "a body over the cap" (limits ~body:299_999 ()) (respond 200 ~body:large);
  refused "a head over the cap" (limits ~head:256 ()) (respond 200 ~headers:["x", String.make 256 'x']);
  refused "too many headers" (limits ~headers:1 ()) (respond 200 ~headers:["x", "1"]);
  strings "a chunked body" ["200 \"ok\""; "transfer-encoding=chunked"]
    (answer (Fake.raw (head ^ "Transfer-Encoding: chunked\r\n\r\n2\r\nok\r\n0\r\n\r\n")));
  (* Whatever the endpoint allows, also no body at all, and without one for HEAD. *)
  List.iter (fun body -> List.iter (fun kind ->
    strings (Printf.sprintf "drips within a cap of %d" body) ["timeout:total"]
      (answer ~kind ~limits:(limits ~body ~head:256 ~headers:1 ()) (Fake.fail Fake.Drips))) [Get; Head]) [0; 1; 2; 5000];
  (* A request that a pipe does not hold is taken whole, or the engine would wait. *)
  let api = Result.get_ok (E.declare ~name:"api" ~endpoint_class:E.External ~host:"api.double.test" ~port:443
      ~methods:[E.Post] ~path_prefix:"/" ~limits:{ (limits ()) with max_request_body = 500_000 }
      ~timeouts:{ resolve_ms = 1000; connect_ms = 1000; handshake_ms = 1000; idle_ms = 1000; total_ms = 9000 }
      ~max_concurrent:1 ()) in
  let body = String.make 500_000 'q' in
  let upload = Q.make ~meth:E.Post ~path:"" ~body () in
  let results, calls = good (scope env [api]
    [ok api; Fake.fail Fake.Silent_before_response api; Fake.fail Fake.Helper_breaks_before_request api] (fun client ->
      List.init 3 (fun _ -> show (I.Client.call client I.Scope.ambient api upload)))) in
  strings "large requests" ["200 \"ok\""; "outcome_unknown"; "helper_broken"] results;
  Alcotest.(check bool) "recorded whole" true (List.for_all (fun call -> Fake.body call = body) calls)

(* The native helper ends with its exit status 1 where a relayed chunk would cross
   the cap that the engine gives it, and drops that chunk. The engine's cap leaves
   room for whatever its parser reads, so within ordinary limits the parser has
   answered before and nothing may change. With the largest bodies the helper's
   own limit of 65 MiB comes first, and only there the end is seen. *)
let test_cap env =
  let small = endpoint ~limits:(limits ~head:256 ~body:64 ()) ~retries:(retry 2) "api" in
  let cap = (2 * (256 + 64)) + 1 + 16384 in
  let extra n = whole ^ String.make (n - String.length whole) 'x' in
  List.iter (fun size ->
    let check name expected step =
      strings (Printf.sprintf "%s, %d bytes" name size) [expected; "api"] (one env small [step small]) in
    check "bytes too many" "malformed_response" (Fake.raw (extra size));
    check "and silence" "malformed_response" (Fake.fail (Fake.Silent_after (extra size)));
    check "a body too large" "response_too_large" (respond 200 ~body:(String.make size 'b')))
    [cap - 1; cap; cap + 1; cap + 16384];
  let limit = 65 * 1024 * 1024 in
  let large = endpoint ~limits:(limits ~body:(64 * 1024 * 1024) ()) ~retries:(retry 2) "api" in
  (* A whole response of so many bytes on the wire. *)
  let chunk = "100\r\n" ^ String.make 256 'c' ^ "\r\n" in
  let block = String.concat "" (List.init 256 (fun _ -> chunk)) in
  let response ?ending size =
    let head = head ^ "Transfer-Encoding: chunked\r\nX-Pad: " and last = "0\r\n\r\n" in
    let room = size - String.length head - 4 - String.length last in
    let count = room / String.length chunk in
    (* Allocate the wire string once, including any replacement terminator. *)
    let prefix = head ^ String.make (room mod String.length chunk) 'p' ^ "\r\n\r\n" in
    let ending = Option.value ending ~default:last in
    let blocks = List.init (count / 256) (fun _ -> block) in
    let tail = List.init (count mod 256) (fun _ -> chunk) in
    let wire = String.concat "" (prefix :: blocks @ tail @ [ending]) in
    Alcotest.(check int) "its size" (size - String.length last + String.length ending) (String.length wire);
    wire, count * 256 in
  let ended ?kind step =
    let result = scope env [large] [step large] (fun client -> match call ?kind client large with
      | Ok r -> Printf.sprintf "%d, %d bytes" r.status (String.length r.body) | Error error -> Er.code error) in
    (* Reclaim the parser's large buffers before constructing the next 65 MiB
       fixture. Collection is outside the timed client call and its scope. *)
    Gc.full_major ();
    match result with
    | Ok (result, _) -> result | Error error -> error in
  let text_at, body = response limit in
  text "at the helper's limit" (Printf.sprintf "200, %d bytes" body) (ended (Fake.raw text_at));
  text "at the limit, then silence" "timeout:idle" (ended (Fake.fail (Fake.Silent_after text_at)));
  (* Only the byte too many is dropped, so nothing but the exit status tells of it. *)
  text "a byte after a whole response" "malformed_response"
    (ended (Fake.raw (fst (response ~ending:"0\r\n\r\nx" limit))));
  (* What the parser would refuse is in the dropped piece, so it is not seen. *)
  text "a chunk too large, dropped" "malformed_response"
    (ended (Fake.raw (fst (response ~ending:"7fffffff\r\n" limit))));
  List.iter (fun more ->
    let beyond = fst (response (limit + more)) in
    let check name = text (Printf.sprintf "%s, %d bytes beyond the limit" name more) in
    check "GET" "malformed_response" (ended (Fake.raw beyond));
    check "unkeyed" "outcome_unknown" (ended ~kind:Post (Fake.raw beyond));
    check "no silence" "malformed_response" (ended (Fake.fail (Fake.Silent_after beyond)))) [1; 16384]

(* The words that the double writes are the native helper's, and the engine reads
   them. The words of a refusal and of the profile come from the engine itself. *)
let test_words _env =
  let read file = In_channel.with_open_bin file In_channel.input_all in
  let contains text word =
    let n = String.length word in
    let rec from i = i + n <= String.length text && (String.sub text i n = word || from (i + 1)) in from 0 in
  let helper = read "../../lib/outbound_pq/native/client.c" and double = read "../../lib/outbound/fake/framework_outbound_fake.ml" in
  List.iter (fun (word, status) ->
    Alcotest.(check bool) (word ^ ": read") true (S.parse word = Some status);
    Alcotest.(check bool) (word ^ ": the helper's") true (contains helper ("\"" ^ word ^ "\\n\""));
    Alcotest.(check bool) (word ^ ": the double's") true (contains double ("\"" ^ word ^ "\"")))
    ["TIMEOUT connect", S.Connect_timeout; "TIMEOUT handshake", S.Handshake_timeout; "FAILED connect", S.Connect_failed];
  Alcotest.(check bool) "a refusal" true (contains helper "\"REFUSED %s\\n\"" && contains double "\"REFUSED \"");
  Alcotest.(check bool) "the relayed chunk" true (contains helper "relay_chunk = 16384 }" && contains double "relay_chunk = 16384\n")

(* {2 Lookups} *)

let test_lookups env =
  let api = endpoint "api" in
  let looked lookup = one env ~lookups:[api, lookup] api [] in
  let answered endpoint lookups others = one env ~lookups ~others endpoint [ok endpoint] in
  strings "fails" ["resolve_failed"] (looked Fake.Lookup_fails);
  strings "hangs" ["timeout:resolve"] (looked Fake.Lookup_hangs);
  strings "not public" ["address_refused:private"] (looked (Fake.Addresses ["10.0.0.1"]));
  strings "one of two" ["address_refused:loopback"] (looked (Fake.Addresses ["1.1.1.1"; "::1"]));
  strings "public" ["200 \"ok\""; "api"] (answered api [api, Fake.Addresses ["1.1.1.1"; "2606:4700::1111"]] []);
  (* Without an entry, whatever the class. *)
  List.iter (fun ranges ->
    let api = endpoint ~endpoint_class:(internal ranges) "api" in
    strings (String.concat " " ranges) ["200 \"ok\""; "api"] (answered api [] []))
    [["127.0.0.0/8"]; ["10.1.2.2/32"]; ["10.1.2.255/32"]; ["::1/128"]; ["fd12:3456::/32"]; ["169.254.169.254/31"];
     ["fd00:ec2::254/127"]; ["100.100.100.200/29"; "10.0.0.0/8"]];
  let inside = endpoint ~endpoint_class:(internal ["10.0.0.0/8"]) "inside" in
  strings "outside its ranges" ["address_refused:outside_declared_range"]
    (one env ~lookups:[inside, Fake.Addresses ["192.168.0.1"]] inside []);
  (* One name has one answer: an entry holds for its host, and without one the
     answer suits every endpoint of the host. *)
  let other = endpoint ~port:8443 "other" in
  strings "another endpoint of the host" ["resolve_failed"] (one env ~lookups:[api, Fake.Lookup_fails] ~others:[api] other []);
  strings "another host" ["200 \"ok\""; "far"]
    (answered (endpoint ~host:"far.double.test" "far") [api, Fake.Lookup_fails] [api]);
  let far = endpoint ~host:"far.double.test" "far" in
  let both = [api, Fake.Lookup_fails; far, Fake.Addresses ["10.0.0.1"]] in
  List.iter (fun lookups ->
    strings "each host its own answer" ["resolve_failed"; "address_refused:private"]
      (fst (good (scope env ~lookups [api; far] [] (fun client -> List.map (fun e -> shown client e) [api; far])))))
    [both; List.rev both];
  let within ranges name = endpoint ~hops:1 ~endpoint_class:(internal ranges) ~prefix:("/" ^ name ^ "/") name in
  let broad = within ["10.0.0.0/8"; "127.0.0.0/8"] "broad" and narrow = within ["10.7.0.0/16"] "narrow" in
  strings "nested ranges" ["200 \"ok\", 1 redirects"; "broad"; "narrow"]
    (one env ~others:[narrow] broad [respond 302 ~headers:["Location", "/narrow/"] broad; ok narrow]);
  let public = endpoint "public" and private_ = endpoint ~port:8443 ~endpoint_class:(internal ["10.0.0.0/8"]) "private" in
  List.iter (fun (asked, others) -> strings "two classes, two ports" ["200 \"ok\""; E.name asked] (answered asked [] others))
    [public, [private_]; private_, [public]];
  (* The engine asks once for a host in a call. *)
  let again = endpoint ~retries:(retry 3) "api" in
  strings "one answer for all attempts" ["200 \"ok\" after 3"; "api"; "api"; "api"]
    (one env again [Fake.fail Fake.Connect_fails again; Fake.fail Fake.Connect_fails again; ok again])

(* {2 Every error} *)

let kind_of = function
  | Er.Endpoint_unknown -> "Endpoint_unknown" | Er.Endpoint_disabled _ -> "Endpoint_disabled" | Er.Overloaded -> "Overloaded"
  | Er.Method_not_allowed -> "Method_not_allowed" | Er.Path_refused -> "Path_refused" | Er.Header_refused -> "Header_refused"
  | Er.Body_too_large -> "Body_too_large" | Er.Grant_required -> "Grant_required" | Er.Grant_refused -> "Grant_refused"
  | Er.Resolve_failed -> "Resolve_failed" | Er.Address_refused _ -> "Address_refused" | Er.Connect_failed -> "Connect_failed"
  | Er.Tls_refused _ -> "Tls_refused" | Er.Helper_broken -> "Helper_broken" | Er.Timeout _ -> "Timeout"
  | Er.Response_too_large -> "Response_too_large" | Er.Malformed_response -> "Malformed_response"
  | Er.Redirect_refused _ -> "Redirect_refused" | Er.Retry_exhausted _ -> "Retry_exhausted"
  | Er.Outcome_unknown -> "Outcome_unknown" | Er.Cancelled -> "Cancelled"

(* A constructor that is new in [kind_of] and not in this list has no case below. *)
let kinds = [ "Endpoint_unknown"; "Endpoint_disabled"; "Overloaded"; "Method_not_allowed"; "Path_refused"; "Header_refused";
              "Body_too_large"; "Grant_refused"; "Resolve_failed"; "Address_refused"; "Connect_failed"; "Tls_refused";
              "Helper_broken"; "Timeout"; "Response_too_large"; "Malformed_response"; "Redirect_refused"; "Retry_exhausted";
              "Outcome_unknown"; "Cancelled" ]

let disabled_reasons = Er.[ Not_configured; Trust_manifest_invalid; Root_unreadable; Root_algorithm; Root_invalid;
                            Root_validity; Crl_unreadable; Crl_algorithm; Crl_signature; Crl_stale; Profile_unavailable;
                            Helper_refused ]
let disabled_number = function
  | Er.Not_configured -> 0 | Er.Trust_manifest_invalid -> 1 | Er.Root_unreadable -> 2 | Er.Root_algorithm -> 3
  | Er.Root_invalid -> 4 | Er.Root_validity -> 5 | Er.Crl_unreadable -> 6 | Er.Crl_algorithm -> 7 | Er.Crl_signature -> 8
  | Er.Crl_stale -> 9 | Er.Profile_unavailable -> 10 | Er.Helper_refused -> 11

let test_errors env =
  let seen = ref [] in
  let note result = (match result with Error error -> seen := kind_of error :: !seen | Ok _ -> ()); show result in
  let check expected ?lookups ?disabled ?(others = []) ?(within = I.Scope.ambient) ?(request = request Get)
      ?(asked = Fun.id) endpoint steps =
    let result, calls = good (scope env ?lookups ?disabled (endpoint :: others) steps (fun client ->
      I.Client.call client within (asked endpoint) request)) in
    text expected expected (note result);
    Alcotest.(check int) (expected ^ ": connections") (List.length steps) (List.length calls) in
  let api = endpoint "api" in
  check "endpoint_unknown" ~asked:(fun _ -> endpoint "api") api [];
  Alcotest.(check (list int)) "every reason" (List.init 12 Fun.id) (List.map disabled_number disabled_reasons);
  List.iter (fun reason ->
    check ("endpoint_disabled:" ^ Er.disabled_label reason) ~disabled:[api, reason] api []) disabled_reasons;
  let other = endpoint "other" in
  check "200 \"ok\"" ~disabled:[other, Er.Crl_stale] ~others:[other] api [ok api];
  check "method_not_allowed" ~request:(Q.make ~meth:E.Put ~path:"" ()) api [];
  check "path_refused" ~request:(Q.make ~meth:E.Get ~path:"../x" ()) api [];
  check "header_refused" ~request:(Q.make ~meth:E.Get ~path:"" ~headers:["Host", Q.Plain "x"] ()) api [];
  check "body_too_large" ~request:(Q.make ~meth:E.Post ~path:"" ~body:(String.make 4097 'b') ()) api [];
  (* The scopes of a reviewed registry. A grant is judged by the real wall clock. *)
  let now = Int64.of_float (Unix.gettimeofday () *. 1000.) in
  let granted seconds = I.Scope.Privileged.granted ~endpoints:["api"] ~expires_ms:(Int64.add now (Int64.mul 1000L seconds)) in
  check "grant_refused" ~within:(I.Scope.Privileged.declared ["other"]) api [];
  check "grant_refused" ~within:(granted (-1L)) api [];
  check "200 \"ok\"" ~within:(granted 3600L) api [ok api];
  check "200 \"ok\"" ~within:(I.Scope.Privileged.declared ["api"]) api [ok api];
  check "resolve_failed" ~lookups:[api, Fake.Lookup_fails] api [];
  let address expected text = check ("address_refused:" ^ expected) ~lookups:[api, Fake.Addresses [text]] api [] in
  address "metadata" "169.254.169.254"; address "unique_local" "fd00::1"; address "documentation" "192.0.2.1";
  check "connect_failed" api [Fake.fail Fake.Connect_fails api];
  check "tls_refused:wrong_name" api [Fake.fail (Fake.Tls_refuses S.Wrong_name) api];
  check "helper_broken" api [Fake.fail Fake.Helper_breaks_before_request api];
  check "timeout:resolve" ~lookups:[api, Fake.Lookup_hangs] api [];
  check "timeout:connect" api [Fake.fail Fake.Connect_times_out api];
  check "timeout:handshake" api [Fake.fail Fake.Handshake_times_out api];
  check "timeout:idle" api [Fake.fail Fake.Silent_before_response api];
  check "timeout:total" api [Fake.fail Fake.Drips api];
  check "response_too_large" api [respond 200 ~body:(String.make 4097 'b') api];
  check "malformed_response" api [Fake.raw "x" api];
  let post = request Post in
  check "outcome_unknown" ~request:post api [Fake.fail Fake.Silent_before_response api];
  let again = endpoint ~retries:(retry 2) "api" in
  check "retry_exhausted:connect_failed" again [Fake.fail Fake.Connect_fails again; Fake.fail Fake.Connect_fails again];
  let first = endpoint ~hops:1 ~prefix:"/first/" "first" and second = endpoint ~hops:1 ~prefix:"/second/" "second" in
  let to_ ?(status = 302) path = respond status ~headers:["Location", path] in
  check "redirect_refused:not_allowed" api [to_ "/" api];
  check "redirect_refused:undeclared_target" first [to_ "/third/" first];
  check "redirect_refused:bad_status" first [to_ ~status:300 "/first/" first];
  check "redirect_refused:hop_limit" ~others:[second] first [to_ "/second/" first; to_ "/first/" second];
  (* A second call beside a call that holds the only slot, and a closed client. *)
  let narrow = endpoint ~max_concurrent:1 "api" in
  let (one, other), calls = good (scope env [narrow] [Fake.fail (Fake.Silent_after part) narrow] (fun client ->
    Fiber.pair (fun () -> call client narrow) (fun () -> call client narrow))) in
  strings "one slot" ["timeout:idle"; "overloaded"] [note one; note other];
  Alcotest.(check int) "one connection" 1 (List.length calls);
  let client = fst (good (scope env [api] [] Fun.id)) in
  text "after the scope" "cancelled" (note (call client api));
  (* [Grant_required] is given in production only, and the double always gives the
     engine [Test], where the ambient scope admits everything. *)
  strings "every constructor but Grant_required" (List.sort compare kinds) (List.sort_uniq compare !seen)

(* {2 Redirects and retries} *)

let test_hops env =
  let first = endpoint ~hops:3 ~retries:(retry 2) "first" in
  let second = endpoint ~hops:3 ~retries:(retry 3) ~host:"second.double.test" "second" in
  let to_ status target = respond status ~headers:["Location", target] in
  let refuses = Fake.fail Fake.Connect_fails in
  let run ?kind steps = one env ?kind ~others:[second] first steps in
  strings "a step for each hop and attempt" ["200 \"ok\" after 3, 1 redirects"; "first"; "first"; "second"; "second"; "second"]
    (run [refuses second; refuses first; to_ 307 "https://second.double.test/in" first; refuses second; ok second]);
  strings "and back" ["200 \"ok\", 2 redirects"; "first"; "second"; "first"]
    (run [to_ 302 "https://second.double.test/" first; to_ 302 "https://api.double.test/" second; ok first]);
  strings "delivered, then unknown" ["outcome_unknown"; "first"; "second"]
    (run ~kind:Post [to_ 307 "https://second.double.test/" first; refuses second]);
  strings "the step of a hop is missing" ["helper_broken"; "unexpected: second"]
    (run [to_ 307 "https://second.double.test/" first]);
  strings "a step of another endpoint is not taken" ["helper_broken"; "unexpected: first"] (run [ok second])

(* {2 The rules of a scope} *)

let test_invalid env =
  let api = endpoint "api" and far = endpoint ~host:"far.double.test" "far" in
  let twin = endpoint ~port:8443 "twin" in
  let tried ?lookups ?disabled steps =
    let called = ref false in
    match scope env ?lookups ?disabled [api; twin] steps (fun _ -> called := true) with
    | Ok ((), calls) -> Printf.sprintf "ok, %d calls" (List.length calls)
    | Error error -> error ^ if !called then ", called" else "" in
  let refused name ?lookups ?disabled steps = text name "invalid script" (tried ?lookups ?disabled steps) in
  let valid name ?lookups ?disabled steps =
    text name (if steps = [] then "ok, 0 calls" else "left: " ^ String.concat " " (List.map (fun _ -> "api") steps) ^ ", called")
      (tried ?lookups ?disabled steps) in
  valid "256 steps" (List.init 256 (fun _ -> ok api));
  refused "257 steps" (List.init 257 (fun _ -> ok api));
  refused "a step of an endpoint that is not registered" [ok api; ok far];
  refused "of an equal declaration" [ok (endpoint "api")];
  refused "a lookup" ~lookups:[far, Fake.Lookup_fails] [];
  refused "a disabled one" ~disabled:[far, Er.Crl_stale] [];
  List.iter (fun status -> refused (string_of_int status) [respond status api]) [-1; 0; 100; 199; 600; 1000];
  List.iter (fun status -> valid (string_of_int status) [respond status api]) [200; 204; 304; 599];
  List.iter (fun status ->
    refused (Printf.sprintf "a body for %d" status) [respond status ~body:"b" api]) [204; 304];
  List.iter (fun (name, value) ->
    refused (Printf.sprintf "%S: %S" name value) [respond 200 ~headers:["x", "1"; name, value] api])
    ["Content-Length", "2"; "content-length", ""; "Transfer-Encoding", "chunked"; "", "x"; "a b", "x"; "a:", "x";
     "Content-Length ", "2"; "x", "1\r\nContent-Length: 0"; "x", "1\n"; "x", "\000"; "x", "\127"];
  valid "a tab and other bytes" [respond 200 ~headers:["X-1", "a\tb \xc3\xa9"] api];
  refused "an unclean end after nothing" [Fake.fail (Fake.Ends_uncleanly_after "") api];
  valid "silence after nothing" [Fake.fail (Fake.Silent_after "") api];
  List.iter (fun addresses -> refused (String.concat "," addresses) ~lookups:[api, Fake.Addresses addresses] [])
    [[]; [""]; ["localhost"]; ["1.1.1.1"; "1.1.1.256"]; ["1.1.1.1/32"]];
  refused "two answers for one host" ~lookups:[api, Fake.Lookup_fails; twin, Fake.Lookup_hangs] [];
  refused "two answers for one endpoint" ~lookups:[api, Fake.Addresses ["1.1.1.1"]; api, Fake.Addresses ["1.0.0.1"]] [];
  valid "the same answer twice" ~lookups:[api, Fake.Addresses ["2606::1"]; twin, Fake.Addresses ["2606:0::1"]] [];
  refused "two reasons" ~disabled:[api, Er.Crl_stale; api, Er.Not_configured] [];
  valid "one reason twice, and another endpoint's" ~disabled:[api, Er.Crl_stale; twin, Er.Not_configured; api, Er.Crl_stale] []

exception Mine of string

let test_scope env =
  let api = endpoint "api" and other = endpoint "other" in
  let within steps run = match scope env [api; other] steps run with
    | Ok (result, calls) -> result :: List.map Fake.name calls | Error error -> [error] in
  strings "the result and the calls in their order" ["200 \"ok\" 200 \"ok\" 200 \"ok\""; "api"; "other"; "api"]
    (within [ok other; ok api; ok api] (fun client ->
      let one = shown client api in let two = shown client other in one ^ " " ^ two ^ " " ^ shown client api));
  strings "each step left" ["left: api other api"] (within [ok api; ok api; ok other; ok api] (fun client -> shown client api));
  strings "the first of two unexpected connections" ["unexpected: other"]
    (within [] (fun client -> ignore (shown client other); shown client api));
  strings "an unexpected connection before the steps left" ["unexpected: other"] (within [ok api] (fun client ->
    text "it gets" "helper_broken" (shown client other); shown client other));
  strings "also behind a request that may not be repeated" ["unexpected: api"]
    (within [] (fun client -> let result = shown ~kind:Post client api in text "it gets" "helper_broken" result; result));
  strings "a refused call takes no step" ["left: api"] (within [ok api] (fun client ->
    show (I.Client.call client I.Scope.ambient api (Q.make ~meth:E.Put ~path:"" ()))));
  (* What [run] raises leaves as it is, whatever else could be said, and the
     client is closed. *)
  let before = open_descriptors () in
  let kept = ref None in
  let keep client = kept := Some client in
  let closed name =
    text (name ^ ": closed") "cancelled" (shown (Option.get !kept) api);
    Alcotest.(check int) (name ^ ": lookups") 0 (I.Resolver.in_flight ());
    Alcotest.(check int) (name ^ ": descriptors") before (open_descriptors ()) in
  let mine = Mine "own" in
  (match within [ok api] (fun client -> keep client; ignore (shown client other); raise mine) with
   | _ -> Alcotest.fail "it returned" | exception raised -> Alcotest.(check bool) "the same exception" true (raised == mine));
  closed "an exception";
  let ended = Fiber.first (fun () -> String.concat " " (within [] (fun client -> keep client; Fiber.await_cancel ())))
      (fun () -> Fiber.yield (); "cancelled") in
  text "a cancellation" "cancelled" ended;
  closed "a cancellation";
  Alcotest.check_raises "a cancelled switch" mine (fun () ->
    ignore (Eio.Switch.run (fun sw ->
      Fiber.fork ~sw (fun () -> Fiber.yield (); raise mine);
      within [] (fun client -> keep client; Fiber.await_cancel ())) : string list));
  closed "a cancelled switch";
  strings "a return" [""] (within [] (fun client -> keep client; ""));
  closed "a return";
  (* Two scopes at once share nothing. *)
  let inner, outer = good (scope env [api] [ok api] (fun outer ->
    let inner = within [respond 201 api] (fun inner -> shown inner api) in
    inner, shown outer api)) |> fst in
  strings "a scope inside another" ["201 \"\""; "api"; "200 \"ok\""] (inner @ [outer])

(* A call in a fiber that outlives the scope, at every moment of its way: it ends
   as with a real client, which is never with an error that nobody scripted. *)
let test_outlives env =
  let api = endpoint "api" in
  let run name ?lookups ?kind steps moments expected =
    let before = open_descriptors () in
    let ends = List.init moments (fun n ->
      Eio.Switch.run @@ fun sw ->
      let result = match scope env ?lookups [api] (List.map (fun step -> step api) steps) (fun client ->
          let result = Fiber.fork_promise ~sw (fun () -> shown ?kind client api) in
          if n = moments - 1 then ignore (Eio.Promise.await result) else for _ = 1 to n do Fiber.yield () done;
          result) with
        | Ok (result, _) -> Some result
        | Error "left: api" -> None
        | Error error -> Alcotest.fail error in
      Alcotest.(check int) (name ^ ": lookups") 0 (I.Resolver.in_flight ());
      Option.map (fun result -> Eio.Promise.await_exn result) result) in
    strings name expected (List.sort_uniq compare (List.filter_map Fun.id ends));
    Alcotest.(check int) (name ^ ": descriptors") before (open_descriptors ()) in
  run "a hanging lookup" ~lookups:[api, Fake.Lookup_hangs] [] 60 ["cancelled"; "timeout:resolve"];
  run "a silent step" [Fake.fail (Fake.Silent_after part)] 150 ["cancelled"; "timeout:idle"];
  run "a silent step, unkeyed" ~kind:Post [Fake.fail Fake.Silent_before_response] 150 ["cancelled"; "outcome_unknown"];
  (* A lookup whose caller has gone finds no limit to pass and hangs until the
     scope ends it. Its place among the lookups of the process is free again. *)
  for n = 0 to 100 do
    let (), calls = good (scope env ~lookups:[api, Fake.Lookup_hangs] [api] [] (fun client ->
      ignore (Fiber.first (fun () -> shown client api) (fun () -> for _ = 1 to n do Fiber.yield () done; "") : string))) in
    Alcotest.(check (pair int int)) "calls and lookups" (0, 0) (List.length calls, I.Resolver.in_flight ())
  done

(* {2 The clock} *)

let test_clock env =
  let hangs endpoint = [endpoint, Fake.Lookup_hangs] in
  let silent = Fake.fail (Fake.Silent_after part) in
  let connect = Fake.fail Fake.Connect_times_out in
  let cases () =
    let api = endpoint "api" in
    let equal = endpoint ~total:30_000 "api" and early = endpoint ~total:20_000 "api" in
    let again ?idle ?connect ?handshake ?total ?(backoff = 30_000) attempts =
      endpoint ?idle ?connect ?handshake ?total ~retries:(retry ~backoff attempts) "api" in
    let refused endpoint = Fake.fail Fake.Connect_fails endpoint in
    let check name expected ?lookups ?kind endpoint steps = name, expected, fun () -> one env ?lookups ?kind endpoint (List.map (fun step -> step endpoint) steps) in
    [ check "a backoff" ["200 \"ok\" after 2"; "api"; "api"] (again 2) [refused; ok];
      check "idle below total" ["timeout:idle"; "api"] api [silent];
      check "idle equal to total" ["timeout:total"; "api"] equal [silent];
      check "total below idle" ["timeout:total"; "api"] early [silent];
      check "total during a backoff" ["timeout:total"; "left: api"] (again ~total:20_000 2) [refused; ok];
      check "total at the end of a backoff" ["timeout:total"; "left: api"] (again ~total:30_000 2) [refused; ok];
      (* 30 s for each connect limit and 1 ms between them. *)
      check "three connect limits" ["retry_exhausted:timeout:connect"; "api"; "api"; "api"]
        (again ~connect:30_000 ~total:90_100 ~backoff:1 3) [connect; connect; connect];
      check "beyond total" ["timeout:total"; "api"; "api"; "api"]
        (again ~connect:30_000 ~total:80_000 ~backoff:1 3) [connect; connect; connect];
      check "a connect limit equal to total" ["timeout:total"; "api"] (endpoint ~connect:30_000 ~total:30_000 "api") [connect];
      check "a handshake limit equal to total" ["timeout:total"; "api"]
        (endpoint ~handshake:30_000 ~total:30_000 "api") [Fake.fail Fake.Handshake_times_out];
      check "a handshake limit beyond total" ["timeout:total"; "left: api"]
        (again ~handshake:30_000 ~total:50_000 ~backoff:1 3) [Fake.fail Fake.Handshake_times_out; Fake.fail Fake.Handshake_times_out; ok];
      check "and a request that is not repeated" ["timeout:total"; "api"] ~kind:Post
        (endpoint ~connect:30_000 ~total:30_000 "api") [connect];
      check "resolve below total" ["timeout:resolve"] ~lookups:(hangs api) api [];
      (let api = endpoint ~resolve:30_000 ~total:30_000 "api" in
       check "resolve equal to total" ["timeout:total"] ~lookups:(hangs api) api []);
      check "drips after a backoff" ["timeout:total"; "api"; "api"] (again 2) [refused; Fake.fail Fake.Drips] ] in
  List.iter (fun (name, expected, run) -> each name expected run) (cases ());
  (* All of it once more, in less than a second. A loaded machine gets three tries. *)
  let timed () =
    let start = Unix.gettimeofday () in
    List.iter (fun (_, _, run) -> ignore (run () : string list)) (cases ());
    Unix.gettimeofday () -. start in
  Alcotest.(check bool) "under a second" true (List.exists (fun () -> timed () < 1.) [(); (); ()])

(* {2 At the same time} *)

let test_fibers env =
  let api = endpoint "api" in
  each "a silent call among others" ["200 \"ok\""; "200 \"ok\""; "200 \"ok\""; "timeout:idle"; "4"] (fun () ->
    let results, calls = good (scope env [api] [ok api; Fake.fail (Fake.Silent_after part) api; ok api; ok api] (fun client ->
      Fiber.List.map (fun () -> shown client api) [(); (); (); ()])) in
    List.sort compare results @ [string_of_int (List.length calls)]);
  each "different endpoints take their own" ["200 \"one\""; "201 \"two\""] (fun () ->
    let other = endpoint "other" in
    fst (good (scope env [api; other] [respond 201 ~body:"two" other; respond 200 ~body:"one" api]
      (fun client -> Fiber.List.map (shown client) [api; other]))));
  (* A caller that gives up, at every moment of its call: before the connection it
     takes no step, and afterwards the next call takes the next one. *)
  let before = open_descriptors () in
  let ends = List.init 150 (fun n ->
    let results = ref [] in
    let note result = results := result :: !results in
    let left = scope env [api] [Fake.fail (Fake.Silent_after part) api; ok api] (fun client ->
      note (Fiber.first (fun () -> shown client api) (fun () -> for _ = 1 to n do Fiber.yield () done; "gave up"));
      note (shown client api)) in
    String.concat ", " (List.rev_append !results [match left with
      | Ok ((), calls) -> string_of_int (List.length calls) | Error error -> error])) in
  let once = "gave up, 200 \"ok\", 2" in
  Alcotest.(check bool) "gave up after the connection" true (List.mem once ends);
  strings "no other end" [] (List.filter (fun ended ->
    not (List.mem ended [once; "gave up, timeout:idle, left: api"; "timeout:idle, 200 \"ok\", 2"])) ends);
  Alcotest.(check int) "descriptors" before (open_descriptors ())

(* The caps of the process are fixed by its first client, and a client with others
   is refused. So one with the defaults of the startup library shows that the
   double, which has run before, has the same. The library starts nothing here:
   there is no helper to copy. *)
let test_caps env =
  let api = endpoint "api" in
  strings "the double" ["200 \"ok\""; "api"] (one env api [ok api]);
  let module Startup = Framework_outbound_startup in
  let settings = Result.get_ok (Startup.settings ~helper:"/nonexistent/helper" ~work_directory:"/nonexistent/work"
      ~trust_manifest:"/nonexistent/trust" ()) in
  List.iter (fun (name, settings) ->
    Startup.with_started env ~expected_sha256:"" settings (registry [api]) @@ fun started ->
    Eio.Switch.run @@ fun sw ->
    match I.Resolver.create ~sw ~max_in_flight:started.max_resolutions (fun ~host:_ ~port:_ -> Error ()) with
    | exception Invalid_argument _ -> Alcotest.failf "%s: other lookups than %d" name started.max_resolutions
    | resolver ->
        match I.Client.create ~sw env ~environment:Framework_core.Configuration.Test ~registry:(registry [api])
            ~material:started.material ~executable:started.executable ~max_helpers:started.max_helpers ~resolver () with
        | exception Invalid_argument _ -> Alcotest.failf "%s: other helpers than %d" name started.max_helpers
        | client -> text name (if settings = None then "endpoint_disabled:not_configured" else "endpoint_disabled:helper_refused")
                      (shown client api))
    ["not configured", None; "default settings", Some settings]

(* A client belongs to one domain: another gets what a real client gives it, and
   no step is taken. Scopes in other domains are independent. *)
let test_domains env =
  let api = endpoint "api" in
  let abroad work = Eio.Domain_manager.run (Eio.Stdenv.domain_mgr env) work in
  let refusal client = abroad (fun () -> match shown client api with
    | result -> result | exception Invalid_argument message -> "refused: " ^ message) in
  let real = Eio.Switch.run @@ fun sw ->
    refusal (I.Client.create ~sw env ~environment:Framework_core.Configuration.Test ~registry:(registry [api])
      ~material:(fun _ -> I.Material.Ready { root = ""; root_sha256 = ""; crl = None; crl_sha256 = None })
      ~executable:(Some "/nonexistent/helper") ~max_helpers:64
      ~resolver:(I.Resolver.create ~sw ~max_in_flight:32 (fun ~host:_ ~port:_ -> Error ())) ()) in
  text "a real client" "refused: Switch accessed from wrong domain!" real;
  let result, calls = good (scope env [api] [ok api] (fun client ->
    let first = refusal client in [first; shown client api])) in
  strings "the double" [real; "200 \"ok\""] result;
  Alcotest.(check int) "one connection" 1 (List.length calls);
  let run step = abroad (fun () -> List.init times (fun _ -> List.hd (one env api [step api]))) in
  let results = Fiber.List.map run [ok; Fake.fail Fake.Silent_before_response; Fake.fail Fake.Connect_times_out] in
  Alcotest.(check bool) "scopes in three domains" true
    (results = List.map (fun result -> List.init times (fun _ -> result)) ["200 \"ok\""; "timeout:idle"; "timeout:connect"])

(* {2 The environment} *)

let test_environment env =
  let api = endpoint "api" in
  let read = "FRAMEWORK_ENV" in
  Fun.protect ~finally:(fun () -> Unix.putenv read "test") @@ fun () ->
  let tried steps =
    let called = ref false in
    let result = match scope env [api] steps (fun _ -> called := true) with Ok _ -> "ok" | Error error -> error in
    result ^ if !called then ", called" else "" in
  List.iter (fun value ->
    (match value with None -> Unix.unsetenv read | Some value -> Unix.putenv read value);
    let name = Option.value value ~default:"(unset)" in
    text name "not a test environment" (tried []);
    text (name ^ ", with a bad script") "not a test environment" (tried [respond 1 api]))
    [None; Some "production"; Some "development"; Some "TEST"; Some "test "; Some ""; Some "testing"];
  Unix.putenv read "test";
  text "test" "ok, called" (tried []);
  let result, _ = good (scope env [api] [ok api] (fun client -> Unix.putenv read "production"; shown client api)) in
  text "read once" "200 \"ok\"" result

(* {2 Records} *)

let contains text part =
  let n = String.length part in
  let rec from i = i + n <= String.length text && (String.sub text i n = part || from (i + 1)) in from 0

let test_records env =
  let first = endpoint ~hops:2 ~prefix:"/v1/" "first" and second = endpoint ~hops:2 ~host:"second.double.test" "second" in
  let secret = Q.Secret (Option.get (Q.secret "hidden-1")) in
  let sent = Q.make ~meth:E.Post ~path:"items" ~query:["k", "a b"] ~idempotency_key:"key-1" ~body:"{\"a\":1}"
      ~headers:["Authorization", secret; "X-Plain", Q.Plain "p"; "X-Other", secret; "Content-Type", Q.Plain "a/b"] () in
  let (), calls = good (scope env [first; second]
    [respond 307 ~headers:["Location", "https://second.double.test/again?q=1"] first;
     respond 303 ~headers:["Location", "/last"] second; ok second] (fun client ->
      text "answer" "200 \"ok\", 2 redirects" (show (I.Client.call client I.Scope.ambient first sent)))) in
  let described call =
    let value = function Fake.Plain text -> text | Fake.Redacted -> "(redacted)" in
    Printf.sprintf "%s %s %s %b [%s] %S" (Fake.name call) (E.method_label (Fake.meth call)) (Fake.target call) (Fake.keyed call)
      (String.concat "; " (List.map (fun (name, v) -> name ^ "=" ^ value v) (Fake.headers call))) (Fake.body call) in
  strings "each connection"
    ["first POST /v1/items?k=a%20b true [authorization=(redacted); x-plain=p; x-other=(redacted); content-type=a/b] \"{\\\"a\\\":1}\"";
     "second POST /again?q=1 true [x-plain=p; content-type=a/b] \"{\\\"a\\\":1}\"";
     "second GET /last true [x-plain=p] \"\""] (List.map described calls);
  let api = endpoint "api" in
  let (), calls = good (scope env [api] [ok api; ok api] (fun client ->
    ignore (shown client api); ignore (shown ~kind:Post client api))) in
  strings "without a key" ["api GET / false [] \"\""; "api POST / false [] \"{}\""] (List.map described calls)

(* What a structural dump sees: objects are opaque to it, as in
   test/fake_redaction. *)
let rec dump value =
  if Obj.is_int value then ""
  else if Obj.tag value = Obj.string_tag then Obj.obj value ^ "\n"
  else if Obj.tag value < Obj.lazy_tag then String.concat "" (List.init (Obj.size value) (fun i -> dump (Obj.field value i)))
  else ""

let test_redaction env =
  let secret = "S3cretHeader" and key = "S3ntinelKey" and body = "S3ntinelBody" and query = "S3ntinelQuery"
  and plain = "S3ntinelPlain" in
  let api = endpoint "api" in
  let sent = Q.make ~meth:E.Post ~path:"" ~query:["q", query] ~idempotency_key:key ~body
      ~headers:["Authorization", Q.Secret (Option.get (Q.secret secret)); "X-Plain", Q.Plain plain] () in
  let silent = Fake.fail Fake.Silent_before_response in
  let printed = Buffer.create 100 in
  let note name value = Buffer.add_string printed (name ^ dump (Obj.repr value)) in
  let send client = I.Client.call client I.Scope.ambient api sent in
  let results, calls = good (scope env [api] [ok api; silent api; Fake.raw "x" api] (fun client ->
    List.init 3 (fun _ -> send client))) in
  note "result" results; note "calls" calls;
  List.iter (fun call -> Buffer.add_string printed (Format.asprintf "%a\n" Fake.pp_call call)) calls;
  note "unexpected" (Fake.with_client env (registry [api]) [] send);
  note "left" (Fake.with_client env (registry [api]) [ok api; ok api] send);
  note "invalid" (Fake.with_client env (registry [api]) [respond 1 api] send);
  (match Fake.with_client env (registry [api]) [ok api] (fun client -> ignore (send client); raise (Mine "raised")) with
   | _ -> Alcotest.fail "it returned" | exception raised -> Buffer.add_string printed (Printexc.to_string raised));
  let printed = Buffer.contents printed in
  List.iter (fun word -> Alcotest.(check bool) ("control: " ^ word) true (contains printed word)) ["api"; "raised"; "authorization"];
  List.iter (fun word -> Alcotest.(check bool) (word ^ " is not printed") false (contains printed word)) [secret; key; body; query; plain];
  let call = List.hd calls in
  text "the printer" "api POST, target 17 bytes, idempotency key, headers authorization x-plain, body 12 bytes"
    (Format.asprintf "%a" Fake.pp_call call);
  text "without a key and headers" "api GET, target 1 bytes, body 0 bytes"
    (Format.asprintf "%a" Fake.pp_call (List.hd (snd (good (scope env [api] [ok api] (fun client -> shown client api))))));
  (* Not only is there no accessor: neither is anywhere behind the value. *)
  let behind = Marshal.to_string call [Marshal.Closures] in
  List.iter (fun word -> Alcotest.(check bool) ("control: behind it, " ^ word) true (contains behind word)) [body; query; plain];
  List.iter (fun word -> Alcotest.(check bool) ("not behind it, " ^ word) false (contains behind word)) [secret; key]

(* {2 A fault of the double itself}

   It has no descriptor left: for a hanging lookup or a silent step, which look
   around with one, or for the start of a helper. The engine takes any exception
   of a lookup for a failed one, and one of the start for a broken helper, so the
   caller would see an error that nobody scripted. In a process of its own, with
   few descriptors. *)
let few case =
  let bound = Bound.start 20. in
  Bound.run bound "few descriptors" @@ fun () -> Eio_main.run @@ fun env ->
  let api = endpoint "api" in
  let taken = ref [] in
  let rec take () = match Unix.openfile "/dev/null" [Unix.O_RDONLY] 0 with
    | fd -> taken := fd :: !taken; take () | exception Unix.Unix_error (Unix.EMFILE, _, _) -> () in
  let rec give n = match !taken with
    | fd :: rest when n > 0 -> Unix.close fd; taken := rest; give (n - 1) | _ -> () in
  let run ?lookups steps work =
    let seen = ref "not called" in
    let ended = match scope (env :> Eio_unix.Stdenv.base) ?lookups [api] steps (fun client ->
        seen := (match work client with
          | result -> result | exception Unix.Unix_error (Unix.EMFILE, _, _) -> "caught EMFILE")) with
      | Ok ((), []) -> "no record" | Ok _ -> "ok" | Error error -> error
      | exception Unix.Unix_error (Unix.EMFILE, _, _) -> "raised EMFILE" in
    give max_int;
    print_endline (!seen ^ ", " ^ ended) in
  match case with
  | "lookup" -> run ~lookups:[api, Fake.Lookup_hangs] [] (fun client -> take (); shown client api)
  | "unscripted" -> run [] (fun client -> take (); shown client api)
  | "start" ->
      for free = 0 to 16 do run [ok api] (fun client -> take (); give free; shown client api) done
  | _ ->
      (* The last descriptor goes at each moment of a call. *)
      for moment = 0 to 100 do
        run [Fake.fail (Fake.Silent_after part) api] (fun client ->
          fst (Fiber.pair (fun () -> try shown client api with Unix.Unix_error (Unix.EMFILE, _, _) -> "caught EMFILE")
                 (fun () -> for _ = 1 to moment do Fiber.yield () done; take ())))
      done

let test_own_fault _env =
  let said case =
    let listed = Unix.open_process_args_in "/bin/sh"
        [| "sh"; "-c"; "ulimit -n 60 && exec \"$0\" few \"$1\""; Sys.executable_name; case |] in
    let lines = In_channel.input_lines listed in
    Alcotest.(check bool) (case ^ ": it ended") true (Unix.close_process_in listed = Unix.WEXITED 0);
    lines in
  strings "a lookup" ["resolve_failed, raised EMFILE"] (said "lookup");
  (* With too few for the engine's own pipes the call fails as a real one does,
     and no step is taken. *)
  let engine = "helper_broken, left: api" and double = "helper_broken, raised EMFILE" and answered = "200 \"ok\", ok" in
  let start = said "start" in
  strings "the start of a helper" [engine; double; answered]
    (List.fold_left (fun ends line -> if List.mem line ends then ends else ends @ [line]) [] start);
  text "enough, as the interface says" answered (List.nth start 8);
  strings "nothing tells of it when there is no step" ["helper_broken, no record"] (said "unscripted");
  let ends = List.sort_uniq compare (said "step") in
  Alcotest.(check bool) "a step, and the caller catches it" true (List.mem "caught EMFILE, raised EMFILE" ends);
  strings "no other end" []
    (List.filter (fun line -> not (List.mem line [engine; double; "caught EMFILE, raised EMFILE"; "timeout:idle, ok"])) ends)

let tests () =
  Unix.putenv "FRAMEWORK_ENV" "test";
  let bound = Bound.start 60. in
  let test name run = Alcotest.test_case name `Quick (fun () ->
    Bound.run bound name (fun () -> Eio_main.run (fun env -> run (env :> Eio_unix.Stdenv.base)))) in
  Alcotest.run "outbound double"
  ["steps", [test "each step" test_steps; test "responses" test_respond; test "the helper's words" test_words; test "the helper's cap" test_cap;
             test "lookups" test_lookups; test "every error" test_errors; test "redirects and retries" test_hops];
   "scope", [test "invalid scripts" test_invalid; test "the rules" test_scope; test "calls that outlive it" test_outlives;
             test "the environment" test_environment; test "a fault of its own" test_own_fault];
   "clock", [test "limits and backoffs" test_clock];
   "at once", [test "fibers" test_fibers; test "domains" test_domains; test "the caps of the process" test_caps];
   "records", [test "what was asked" test_records; test "nothing private" test_redaction]]

let () = match Sys.argv with
  | [| _; "few"; case |] -> Unix.putenv "FRAMEWORK_ENV" "test"; few case
  | _ -> tests ()
