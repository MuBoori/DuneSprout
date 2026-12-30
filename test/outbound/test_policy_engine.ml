(* outbound-01 Task 8: the pure redirect and retry decisions, redirect-target
   matching and the rewrite of an admitted request for a redirect target. *)
module I = Framework_outbound_internal
module E = I.Endpoint
module P = I.Policy
module Q = I.Request
module Er = I.Error
module S = I.Status_record

let declare ?(name = "api") ?(port = 443) ?(methods = [E.Get]) ?(path_prefix = "/v1/") ?(credential_headers = [])
    ?(max_request_body = 8) () =
  match E.declare ~name ~endpoint_class:E.External ~host:"api.example.test" ~port ~methods ~path_prefix
          ~credential_headers
          ~limits:E.{ max_request_body; max_response_head = 1024; max_response_headers = 8; max_response_body = 64 }
          ~timeouts:E.{ resolve_ms = 10; connect_ms = 10; handshake_ms = 10; idle_ms = 10; total_ms = 100 }
          ~max_concurrent:1 () with
  | Ok e -> e
  | Error _ -> assert false

let base = declare ()

let locations () =
  let some = function
    | Some (l : P.location) ->
        Printf.sprintf "%s:%d%s%s" l.host l.port l.path (Option.fold ~none:"" ~some:(fun q -> "?" ^ q) l.query)
    | None -> "none" in
  List.iter (fun (value, expected) -> Alcotest.(check string) value expected (some (P.location ~base value)))
    [ "https://API.example.test/v1/x", "api.example.test:443/v1/x";
      "https://api.example.test:8443/a", "api.example.test:8443/a";
      "https://api.example.test", "api.example.test:443/"; "/v1/y", "api.example.test:443/v1/y";
      "/v1/y?a=1&b=?", "api.example.test:443/v1/y?a=1&b=?"; "/v1/y?", "api.example.test:443/v1/y?";
      "http://api.example.test/v1/x", "none"; "//evil.test/x", "none"; "https:///x", "none";
      "https://user@api.example.test/x", "none"; "https://api.example.test@evil.test/x", "none";
      "https://127.0.0.1/x", "none"; "https://[::1]/x", "none"; "https://0x7f.1/x", "none";
      "https://api.example.test/x#f", "none"; "https://api.example.test?x=1", "none";
      "https://api.example.test\\@evil.test/x", "none"; "https://api.example.test:/x", "none";
      "https://api.example.test:0/x", "none"; "https://api.example.test:65536/x", "none";
      "https://api.example.test:0443/x", "none"; "https://api.example.test:0x1bb/x", "none";
      "https://api.example.test:443:443/x", "none"; "https://api.example.test./x", "none";
      "v1/relative", "none"; "", "none"; "?a=1", "none"; "/v1/a b", "none"; "/v1/a\tb", "none"; "/v1/\127", "none";
      "/" ^ String.make 2047 'a', "api.example.test:443/" ^ String.make 2047 'a'; "/" ^ String.make 2048 'a', "none" ];
  Alcotest.(check (list int)) "redirect statuses" [301; 302; 303; 307; 308]
    (List.filter P.is_redirect (List.init 600 Fun.id))

(* Every error constructor and phase, with the only four that are retried
   when nothing was sent (E11). *)
let before_write =
  [ Er.Connect_failed, true; Er.Timeout Er.Connect, true; Er.Timeout Er.Handshake, true;
    Er.Tls_refused S.Helper_failed, true;
    Er.Timeout Er.Resolve, false; Er.Timeout Er.Idle, false; Er.Timeout Er.Total, false; Er.Helper_broken, false;
    Er.Overloaded, false; Er.Tls_refused S.Group, false; Er.Tls_refused S.Wrong_name, false;
    Er.Tls_refused S.Peer_aborted, false; Er.Tls_refused S.Untrusted_root, false; Er.Endpoint_unknown, false;
    Er.Endpoint_disabled Er.Crl_stale, false; Er.Method_not_allowed, false; Er.Path_refused, false;
    Er.Header_refused, false; Er.Body_too_large, false; Er.Grant_required, false; Er.Grant_refused, false;
    Er.Resolve_failed, false; Er.Address_refused I.Address.Private, false; Er.Response_too_large, false;
    Er.Malformed_response, false; Er.Redirect_refused Er.Not_allowed, false;
    Er.Retry_exhausted Er.Connect_failed, false; Er.Outcome_unknown, false; Er.Cancelled, false ]

let retries () =
  let policy = E.Retry { attempts = 3; base_backoff_ms = 10; max_backoff_ms = 40; retry_statuses = [503] } in
  let again ?(policy = policy) ?(eligible = true) attempt outcome =
    P.retry policy ~eligible ~attempt ~random:(fun _ -> 0) outcome <> P.Stop in
  let check name expected value = Alcotest.(check bool) name expected value in
  check "declared status" true (again 1 (`Status 503));
  check "second attempt" true (again 2 (`Status 503));
  check "other status" false (again 1 (`Status 500));
  check "budget" false (again 3 (`Status 503));
  check "not eligible" false (again ~eligible:false 1 (`Before_write Er.Connect_failed));
  check "not eligible, status" false (again ~eligible:false 1 (`Status 503));
  check "no policy" false (again ~policy:E.No_retries 1 (`Status 503));
  List.iter (fun (error, expected) ->
    check ("before the write: " ^ Er.code error) expected (again 1 (`Before_write error));
    (* After the write only a connection that ended without a response byte. *)
    check ("after the write, ended unanswered: " ^ Er.code error) (error = Er.Malformed_response)
      (again 1 (`After_write (error, true)));
    check ("after the write, otherwise: " ^ Er.code error) false (again 1 (`After_write (error, false)))) before_write

(* What a helper is given of the call's total: rounded up, at least 1 ms. *)
let remaining () =
  let left ns = P.remaining_ms ~total_ms:100 ~elapsed:(Mtime.Span.of_uint64_ns ns) in
  List.iter (fun (ns, expected) -> Alcotest.(check int) (Int64.to_string ns) expected (left ns))
    [0L, 100; 1L, 100; 999_999L, 100; 1_000_000L, 99; 1_000_001L, 99; 98_999_999L, 2; 99_000_000L, 1;
     99_999_999L, 1; 100_000_000L, 1; 100_000_001L, 1; 5_000_000_000L, 1]

let backoff () =
  let delay ?(base_backoff_ms = 10) ?(max_backoff_ms = 40) ~random attempt =
    match P.retry (E.Retry { attempts = max_int; base_backoff_ms; max_backoff_ms; retry_statuses = [503] })
            ~eligible:true ~attempt ~random (`Status 503) with
    | P.Retry_after_ms ms -> ms
    | P.Stop -> Alcotest.fail "stopped" in
  let least = delay ~random:(fun _ -> 0) and most = delay ~random:(fun bound -> bound - 1) in
  Alcotest.(check (list int)) "least" [5; 10; 20; 20; 20] (List.map least [1; 2; 3; 4; 5]);
  Alcotest.(check (list int)) "most" [10; 20; 40; 40; 40] (List.map most [1; 2; 3; 4; 5]);
  (* No shift or product overflows, whatever the attempt number and policy. *)
  List.iter (fun attempt ->
    Alcotest.(check int) (string_of_int attempt) 40 (most attempt);
    Alcotest.(check int) "largest ceiling" max_int
      (delay ~max_backoff_ms:max_int ~random:(fun bound -> bound - 1) attempt))
    [62; 63; 64; 65; 1000; max_int - 1]

let jitter () =
  let jitter = P.jitter () in
  let draws () = List.for_all (fun _ -> let n = P.draw jitter 7 in n >= 0 && n < 7) (List.init 20_000 Fun.id) in
  Alcotest.(check bool) "in range from several domains" true
    (List.for_all Domain.join (List.init 4 (fun _ -> Domain.spawn draws)));
  Alcotest.(check bool) "not constant" true
    (List.length (List.sort_uniq compare (List.init 200 (fun _ -> P.draw jitter 1000))) > 1);
  Alcotest.(check int) "a bound of one" 0 (P.draw jitter 1)

let targets () =
  let registry = match I.Registry.make
      [ declare (); declare ~name:"deep" ~path_prefix:"/v1/deep/" (); declare ~name:"other-port" ~port:8443 ();
        declare ~name:"twin-b" ~path_prefix:"/twin/" (); declare ~name:"twin-a" ~path_prefix:"/twin/" ();
        declare ~name:"wide" () ] with
    | Ok r -> r | Error _ -> assert false in
  let found ?(host = "api.example.test") ?(port = 443) ?(from = "api") path =
    Option.fold ~none:"none" ~some:E.name
      (I.Registry.match_target registry ~from:(Option.get (I.Registry.find registry from)) ~host ~port ~path) in
  let check expected value = Alcotest.(check string) expected expected value in
  check "api" (found "/v1/x"); check "deep" (found "/v1/deep/x"); check "deep" (found "/v1/deep/");
  check "api" (found "/v1/deep"); check "none" (found "/v1"); check "none" (found "/V1/x"); check "none" (found "/");
  check "other-port" (found ~port:8443 "/v1/deep/x"); check "none" (found ~port:444 "/v1/x");
  check "none" (found ~host:"evil.example.test" "/v1/x"); check "twin-a" (found "/twin/x");
  (* Of equal matches the endpoint that answered wins (E12), but never over a
     longer prefix or for a place it does not match. *)
  check "twin-b" (found ~from:"twin-b" "/twin/x"); check "twin-a" (found ~from:"twin-a" "/twin/x");
  check "deep" (found ~from:"api" "/v1/deep/x"); check "deep" (found ~from:"wide" "/v1/deep/x"); check "api" (found ~from:"twin-b" "/v1/x");
  check "none" (found ~from:"twin-b" ~port:444 "/twin/x")

let classes () =
  let inside = match E.declare ~name:"inside" ~endpoint_class:(E.Internal (Option.to_list (E.range "10.0.0.0/8")))
      ~host:"inside.example.test" ~port:443 ~methods:[E.Get] ~path_prefix:"/" ~limits:(E.limits base)
      ~timeouts:(E.timeouts base) ~max_concurrent:1 () with Ok e -> e | Error _ -> assert false in
  let check name expected value = Alcotest.(check bool) name expected value in
  List.iter (fun (name, from, target, redirect, body) ->
    check (name ^ ": redirect") redirect (P.may_redirect ~from ~target);
    check (name ^ ": body") body (P.may_send_body ~from ~target))
    ["out to out", base, base, true, true; "in to in", inside, inside, true, true;
     "in to out", inside, base, true, false; "out to in", base, inside, false, true]

let admitted ?(endpoint = declare ~methods:[E.Get; E.Head; E.Post; E.Put] ()) request =
  match Q.admit endpoint request with Ok a -> a | Error _ -> Alcotest.fail "not admitted"

let label = function
  | Ok a -> List.hd (String.split_on_char '\r' (Q.wire a ~drop_credentials:false))
  | Error Q.Method_not_allowed -> "method" | Error Q.Path_refused -> "path"
  | Error Q.Header_refused -> "header" | Error Q.Body_too_large -> "body"

let rewrites () =
  let target = declare ~name:"next" ~methods:[E.Get; E.Post; E.Head] ~path_prefix:"/v2/" ~credential_headers:["x-key"] () in
  let go ?(target = target) ?(path = "/v2/a") ?query ?(status = 307) request =
    Q.redirect (admitted request) ~target ~path ~query ~status in
  let check name expected value = Alcotest.(check string) name expected (label value) in
  let post ?headers ?(body = "{}") () = Q.make ~meth:E.Post ~path:"x" ?headers ~body ~idempotency_key:"k-1" () in
  List.iter (fun status -> check "method kept" "POST /v2/a HTTP/1.1" (go ~status (post ()))) [301; 302; 307; 308];
  check "303" "GET /v2/a HTTP/1.1" (go ~status:303 (post ()));
  check "303 HEAD" "HEAD /v2/a HTTP/1.1" (go ~status:303 (Q.make ~meth:E.Head ~path:"x" ()));
  let ends text suffix = String.ends_with ~suffix text in
  let wire = function Ok a -> Q.wire a ~drop_credentials:false | Error _ -> Alcotest.fail "refused" in
  Alcotest.(check bool) "body kept" true (ends (wire (go (post ()))) "\r\n\r\n{}");
  List.iter (fun meth ->
    Alcotest.(check bool) "303 drops the body" true
      (ends (wire (go ~status:303 (Q.make ~meth ~path:"x" ~body:"{}" ()))) "\r\n\r\n")) [E.Post; E.Head; E.Put];
  (* A 303 drops the content headers with the body, whatever their form (E12). *)
  let headers = ["Content-Type", Q.Plain "text/plain"; "content_language", Q.Plain "en";
                 "content-signature", Q.Secret (Option.get (Q.secret "s")); "x-content", Q.Plain "kept"] in
  let sent status meth =
    let text = String.lowercase_ascii (wire (go ~status (Q.make ~meth ~path:"x" ~headers ~body:"{}" ()))) in
    List.filter (fun line -> List.exists (fun prefix -> String.starts_with ~prefix line)
                    ["content-"; "content_"; "x-content"]) (String.split_on_char '\n' text) |> List.length in
  Alcotest.(check (list int)) "303" [1; 1; 1] (List.map (sent 303) [E.Post; E.Head; E.Put]);
  Alcotest.(check int) "307" 5 (sent 307 E.Post);
  List.iter (fun (status, meth, body, expected) ->
    Alcotest.(check bool) (Printf.sprintf "body after %d" status) expected
      (Q.redirect_has_body (admitted (Q.make ~meth ~path:"x" ~body ())) ~status))
    [307, E.Post, "{}", true; 302, E.Put, "{}", true; 307, E.Post, "", false; 303, E.Post, "{}", false;
     303, E.Head, "{}", false];
  Alcotest.(check bool) "a key stays eligible" true (match go (post ()) with Ok a -> Q.retry_eligible a | Error _ -> false);
  (* The target's own rules, as for a caller's request. *)
  check "method set" "method" (go (Q.make ~meth:E.Put ~path:"x" ()));
  check "outside the prefix" "path" (go ~path:"/v1/a" (post ()));
  check "shorter than the prefix" "path" (go ~path:"/" (post ()));
  List.iter (fun path -> check path "path" (go ~path (post ())))
    ["/v2/../a"; "/v2/%2e%2e/a"; "/v2/a%2fb"; "/v2/%252e%252e/a"; "/v2//a"; "/v2/%E2%80%A4/a"; "/v2/\xe2\x80\xa4/a"];
  List.iter (fun query -> check query "path" (go ~query (post ())))
    ["a=%zz"; "=1"; "a=1&&b=2"; "a=1&"; "a b=1"; "a=\xc3\xa9"; "a=\"1\""; "k=" ^ String.make 1025 'v';
     String.concat "&" (List.init 65 (Printf.sprintf "k%d=1"))];
  List.iter (fun query -> check query ("POST /v2/a?" ^ query ^ " HTTP/1.1") (go ~query (post ())))
    [""; "flag"; "a=b=c"; "a=%2e%2e%2F&b=x+y"; "u=/p?q:@"];
  check "body limit" "body" (go ~target:(declare ~methods:[E.Post] ~path_prefix:"/v2/" ~max_request_body:1 ()) (post ()));
  check "a plain header the target holds secret" "header" (go (post ~headers:["x-key", Q.Plain "v"] ()));
  check "a secret header" "POST /v2/a HTTP/1.1"
    (go (post ~headers:["x-key", Q.Secret (Option.get (Q.secret "v"))] ()))

let () = Alcotest.run "outbound-policy"
  [ "redirect", [ Alcotest.test_case "locations" `Quick locations; Alcotest.test_case "targets" `Quick targets;
                  Alcotest.test_case "classes" `Quick classes;
                  Alcotest.test_case "rewrites" `Quick rewrites ];
    "retry", [ Alcotest.test_case "decisions" `Quick retries; Alcotest.test_case "backoff" `Quick backoff;
               Alcotest.test_case "remaining total" `Quick remaining;
               Alcotest.test_case "jitter" `Quick jitter ] ]
