module E = Framework_outbound_internal.Endpoint
module Q = Framework_outbound_internal.Request

let limits = E.{ max_request_body = 8; max_response_head = 1024; max_response_headers = 8; max_response_body = 64 }
let timeouts = E.{ resolve_ms = 100; connect_ms = 100; handshake_ms = 100; idle_ms = 100; total_ms = 1000 }

let endpoint = match E.declare ~name:"api" ~endpoint_class:E.External ~host:"api.example.test" ~port:8443
    ~methods:[E.Get; E.Post] ~path_prefix:"/v1/" ~credential_headers:["x-api-key"]
    ~limits ~timeouts ~max_concurrent:1 () with Ok e -> e | Error _ -> assert false

let wide = match E.declare ~name:"wide" ~endpoint_class:E.External ~host:"API.Example.Test" ~port:443
    ~methods:[E.Get; E.Head; E.Post; E.Put; E.Patch; E.Delete; E.Options] ~path_prefix:"/"
    ~limits ~timeouts ~max_concurrent:1 () with Ok e -> e | Error _ -> assert false

let secret = Option.get (Q.secret "s3cr3t-sentinel")

let label = function
  | Ok _ -> "admitted" | Error Q.Method_not_allowed -> "method" | Error Q.Path_refused -> "path"
  | Error Q.Header_refused -> "header" | Error Q.Body_too_large -> "body"

let refused ?(endpoint = endpoint) expected request =
  let expected = label (Error expected) in
  Alcotest.(check string) expected expected (label (Q.admit endpoint request))

let admitted ?(endpoint = endpoint) request =
  match Q.admit endpoint request with
  | Ok a -> a
  | Error _ as e -> Alcotest.failf "expected admission, got %s" (label e)

let contains text needle =
  let n = String.length needle in
  let rec find i = i + n <= String.length text && (String.sub text i n = needle || find (i + 1)) in
  find 0

(* The plan's admission vectors. *)
let admission () =
  refused Q.Method_not_allowed (Q.make ~meth:E.Delete ~path:"items" ());
  List.iter (fun path -> refused Q.Path_refused (Q.make ~meth:E.Get ~path ()))
    ["../admin"; "a/../b"; "a/./b"; "a%2fb"; "a%2Fb"; "a%5cb"; "%2e%2e/x"; "a\000b"; "a\rb"; "a?b"; "a#b";
     "a//b"; "/abs"; "a%zz"];
  List.iter (fun name -> refused Q.Header_refused (Q.make ~meth:E.Get ~path:"" ~headers:[name, Q.Plain "v"] ()))
    ["Host"; "Connection"; "Keep-Alive"; "Transfer-Encoding"; "TE"; "Trailer"; "Upgrade"; "Proxy-Connection";
     "Content-Length"; "Expect"; "Accept-Encoding"; "Idempotency-Key"; "Bad Name"; "X-A\r\nX-B"];
  refused Q.Header_refused (Q.make ~meth:E.Get ~path:"" ~headers:["x-ok", Q.Plain "a\r\nInjected: 1"] ());
  refused Q.Header_refused (Q.make ~meth:E.Get ~path:"" ~headers:["authorization", Q.Plain "plain"] ());
  refused Q.Header_refused (Q.make ~meth:E.Get ~path:"" ~headers:["x-api-key", Q.Plain "plain"] ());
  refused Q.Header_refused (Q.make ~meth:E.Get ~path:"" ~headers:["x-a", Q.Plain "1"; "X-A", Q.Plain "2"] ());
  refused Q.Body_too_large (Q.make ~meth:E.Post ~path:"" ~body:"123456789" ());
  Alcotest.(check bool) "secret refuses CRLF" true (Q.secret "a\r\nb" = None)

(* Controller additions: injection, hop-by-hop, Proxy-*, credential handling,
   method/path/query validation and body bounds, with accepted guards. *)
let admission_strict () =
  (* methods *)
  List.iter (fun meth -> refused Q.Method_not_allowed (Q.make ~meth ~path:"" ()))
    [E.Head; E.Put; E.Patch; E.Delete; E.Options];
  ignore (admitted (Q.make ~meth:E.Get ~path:"" ()));
  (* paths: dot segments in every encoding, separators, controls, delimiters *)
  List.iter (fun path -> refused Q.Path_refused (Q.make ~meth:E.Get ~path ()))
    ["."; ".."; "./a"; "a/."; "a/.."; "%2e"; "%2E"; "%2e%2E"; ".%2e"; "%2e."; "a/%2e%2e"; "a/%2E%2e/b";
     "a%2f..%2fb"; "a%5Cb"; "a\\b"; "a%00b"; "a%0d%0ab"; "a%0Ab"; "a%7fb"; "a%09b"; "a\nb"; "a\tb"; "a b";
     "a\127b"; "a\128b"; "/"; "//"; "a//"; "a/b//c"; "?"; "#"; "a%"; "a%2"; "a%g0"; "a%%41"; "a\"b"; "a<b";
     "a[b"; "a{b"; "a|b"; "a^b"; "a`b"; String.make 2049 'a'];
  List.iter (fun path -> ignore (admitted (Q.make ~meth:E.Get ~path ())))
    [""; "a"; "a/"; "a/b/c"; "a%20b"; "a%41b"; "..a"; "a.."; "a..b"; "a:b@c"; "a!$&'()*+,;=b"; "~user";
     String.make 2048 'a'];
  (* query parameters *)
  refused Q.Path_refused (Q.make ~meth:E.Get ~path:"" ~query:["", "v"] ());
  refused Q.Path_refused (Q.make ~meth:E.Get ~path:"" ~query:[String.make 1025 'k', "v"] ());
  refused Q.Path_refused (Q.make ~meth:E.Get ~path:"" ~query:["k", String.make 1025 'v'] ());
  refused Q.Path_refused (Q.make ~meth:E.Get ~path:"" ~query:(List.init 65 (fun i -> string_of_int i, "v")) ());
  ignore (admitted (Q.make ~meth:E.Get ~path:"" ~query:(List.init 64 (fun i -> string_of_int i, "")) ()));
  (* header names: framework-owned and hop-by-hop in any case, all Proxy-*, injection *)
  List.iter (fun name ->
    refused Q.Header_refused (Q.make ~meth:E.Get ~path:"" ~headers:[name, Q.Plain "v"] ());
    refused Q.Header_refused (Q.make ~meth:E.Get ~path:"" ~headers:[name, Q.Secret secret] ()))
    ["HOST"; "host"; "connection"; "KEEP-ALIVE"; "transfer-encoding"; "te"; "TRAILER"; "upgrade";
     "content-length"; "EXPECT"; "accept-encoding"; "idempotency-key"; "Proxy-Authorization"; "proxy-authorization";
     "Proxy-Authenticate"; "PROXY-FOO"; "proxy-"; ""; " "; "X A"; "X-A:"; "X-A\000"; "X-A\r"; "X-A\n";
     "X-A\t"; "(x)"; "x/y"; "x@y"; "x\"y"; "x\127"; "x\200"; String.make 65 'x'];
  ignore (admitted (Q.make ~meth:E.Get ~path:"" ~headers:[String.make 64 'x', Q.Plain "v"] ()));
  ignore (admitted (Q.make ~meth:E.Get ~path:"" ~headers:["X-Proxy", Q.Plain "v"; "Content-Type", Q.Plain "a/b"] ()));
  (* header values: CR, LF, NUL, other controls; tab and high bytes are data *)
  List.iter (fun value -> refused Q.Header_refused (Q.make ~meth:E.Get ~path:"" ~headers:["x-a", Q.Plain value] ()))
    ["a\rb"; "a\nb"; "a\000b"; "a\r\nInjected: 1"; "\r\n"; "a\001b"; "a\127b"; "a\027b"; String.make 8193 'v'];
  ignore (admitted (Q.make ~meth:E.Get ~path:"" ~headers:["x-a", Q.Plain "a\tb \xc3\xa9"; "x-b", Q.Plain ""] ()));
  ignore (admitted (Q.make ~meth:E.Get ~path:"" ~headers:["x-a", Q.Plain (String.make 8192 'v')] ()));
  (* credential headers must be Secret whatever their case; always-secret names
     apply to every endpoint, declared names to their endpoint *)
  List.iter (fun name ->
    refused Q.Header_refused (Q.make ~meth:E.Get ~path:"" ~headers:[name, Q.Plain "plain"] ()))
    ["Authorization"; "AUTHORIZATION"; "cookie"; "Cookie"; "X-Api-Key"; "X-API-KEY"];
  refused ~endpoint:wide Q.Header_refused (Q.make ~meth:E.Get ~path:"" ~headers:["cookie", Q.Plain "c"] ());
  ignore (admitted ~endpoint:wide (Q.make ~meth:E.Get ~path:"" ~headers:["x-api-key", Q.Plain "not declared here"] ()));
  ignore (admitted (Q.make ~meth:E.Get ~path:"" ~headers:["Authorization", Q.Secret secret; "X-Api-Key", Q.Secret secret;
                                                           "Cookie", Q.Secret secret] ()));
  (* duplicates, case-insensitively, including Plain/Secret mixes *)
  refused Q.Header_refused (Q.make ~meth:E.Get ~path:"" ~headers:["authorization", Q.Secret secret;
                                                                  "Authorization", Q.Secret secret] ());
  refused Q.Header_refused (Q.make ~meth:E.Get ~path:"" ~headers:["x-a", Q.Plain "1"; "x-b", Q.Plain "2";
                                                                  "X-a", Q.Secret secret] ());
  refused Q.Header_refused (Q.make ~meth:E.Get ~path:"" ~headers:(List.init 65 (fun i -> Printf.sprintf "x-%d" i, Q.Plain "v")) ());
  ignore (admitted (Q.make ~meth:E.Get ~path:"" ~headers:(List.init 64 (fun i -> Printf.sprintf "x-%d" i, Q.Plain "v")) ()));
  (* idempotency key charset and length *)
  List.iter (fun key -> refused Q.Header_refused (Q.make ~meth:E.Post ~path:"" ~idempotency_key:key ()))
    [""; "a b"; "a\r\nX: 1"; "a\000"; "a/b"; "a=b"; "a\"b"; String.make 129 'k'];
  ignore (admitted (Q.make ~meth:E.Post ~path:"" ~idempotency_key:"Az09-_.:" ()));
  ignore (admitted (Q.make ~meth:E.Post ~path:"" ~idempotency_key:(String.make 128 'k') ()));
  (* body bound is inclusive *)
  ignore (admitted (Q.make ~meth:E.Post ~path:"" ~body:"12345678" ()));
  refused Q.Body_too_large (Q.make ~meth:E.Post ~path:"" ~body:(String.make 1000 'x') ());
  (* refusal order: method before path before headers before body *)
  refused Q.Method_not_allowed (Q.make ~meth:E.Put ~path:"../x" ~headers:["Host", Q.Plain "h"] ~body:"123456789" ());
  refused Q.Path_refused (Q.make ~meth:E.Post ~path:"../x" ~headers:["Host", Q.Plain "h"] ~body:"123456789" ());
  refused Q.Header_refused (Q.make ~meth:E.Post ~path:"x" ~headers:["Host", Q.Plain "h"] ~body:"123456789" ())

let secrets () =
  List.iter (fun value -> Alcotest.(check bool) (Printf.sprintf "secret %S refused" value) true (Q.secret value = None))
    [""; "a\rb"; "a\nb"; "a\000b"; "\r\n"; "a\001b"; "a\127b"; String.make 8193 's'];
  List.iter (fun value -> Alcotest.(check bool) "secret accepted" true (Q.secret value <> None))
    ["s"; "Bearer a.b.c"; "a\tb"; String.make 8192 's'];
  Alcotest.(check string) "redacted" "<redacted>" (Format.asprintf "%a" Q.pp_secret secret);
  Alcotest.(check string) "redacted in a list" "[<redacted>; <redacted>]"
    (Format.asprintf "[%a]" (Format.pp_print_list ~pp_sep:(fun f () -> Format.pp_print_string f "; ") Q.pp_secret)
       [secret; secret])

let wire () =
  let request = Q.make ~meth:E.Post ~path:"items/a%20b" ~query:["q", "x y"; "k", "&"]
      ~headers:["authorization", Q.Secret secret; "x-trace", Q.Plain "t1"] ~body:"{}" ~idempotency_key:"key-1" () in
  match Q.admit endpoint request with
  | Error _ -> Alcotest.fail "admitted"
  | Ok admitted ->
      Alcotest.(check string) "wire"
        "POST /v1/items/a%20b?q=x%20y&k=%26 HTTP/1.1\r\nHost: api.example.test:8443\r\nConnection: close\r\n\
         Accept-Encoding: identity\r\nContent-Length: 2\r\nIdempotency-Key: key-1\r\n\
         authorization: s3cr3t-sentinel\r\nx-trace: t1\r\n\r\n{}" (Q.wire admitted ~drop_credentials:false);
      let stripped = Q.wire admitted ~drop_credentials:true in
      Alcotest.(check bool) "credentials dropped" false (contains stripped "sentinel");
      Alcotest.(check string) "redacted" "<redacted>" (Format.asprintf "%a" Q.pp_secret secret);
      Alcotest.(check bool) "keyed POST is retry-eligible" true (Q.retry_eligible admitted)

let wire_strict () =
  let wire ?(drop = false) ?(endpoint = wide) request = Q.wire (admitted ~endpoint request) ~drop_credentials:drop in
  (* port 443 is omitted from Host; the host is the normalized declaration *)
  Alcotest.(check string) "get on 443"
    "GET /x HTTP/1.1\r\nHost: api.example.test\r\nConnection: close\r\nAccept-Encoding: identity\r\n\r\n"
    (wire (Q.make ~meth:E.Get ~path:"x" ()));
  (* bodiless methods without a body send no Content-Length; body-carrying
     methods always do, even when empty *)
  List.iter (fun meth ->
    Alcotest.(check bool) (E.method_label meth ^ " has no Content-Length") false
      (contains (wire (Q.make ~meth ~path:"" ())) "Content-Length"))
    [E.Get; E.Head; E.Options; E.Delete];
  List.iter (fun meth ->
    Alcotest.(check bool) (E.method_label meth ^ " has Content-Length: 0") true
      (contains (wire (Q.make ~meth ~path:"" ())) "\r\nContent-Length: 0\r\n"))
    [E.Post; E.Put; E.Patch];
  Alcotest.(check bool) "DELETE with a body declares it" true
    (contains (wire (Q.make ~meth:E.Delete ~path:"" ~body:"abc" ())) "\r\nContent-Length: 3\r\n\r\nabc");
  (* query encoding cannot inject delimiters, CRLF or spaces *)
  Alcotest.(check string) "query encoding"
    "GET /?a%3Db%26c=%0D%0A%20%23%3F%2F%25&~-._=%C3%A9 HTTP/1.1\r\n"
    (List.hd (String.split_on_char '\n' (wire (Q.make ~meth:E.Get ~path:"" ~query:["a=b&c", "\r\n #?/%"; "~-._", "\xc3\xa9"] ())))
     ^ "\n");
  (* user header names are lowercased; framework headers come first, once *)
  let text = wire (Q.make ~meth:E.Get ~path:"" ~headers:["X-Trace", Q.Plain "t"; "Cookie", Q.Secret secret] ()) in
  Alcotest.(check string) "header order"
    "GET / HTTP/1.1\r\nHost: api.example.test\r\nConnection: close\r\nAccept-Encoding: identity\r\n\
     x-trace: t\r\ncookie: s3cr3t-sentinel\r\n\r\n" text;
  (* drop_credentials removes every Secret value and keeps Plain headers *)
  let dropped = wire ~drop:true (Q.make ~meth:E.Post ~path:"" ~headers:["Cookie", Q.Secret secret; "x-a", Q.Plain "keep";
                                                                     "x-b", Q.Secret secret] ~body:"b" ()) in
  Alcotest.(check string) "dropped"
    "POST / HTTP/1.1\r\nHost: api.example.test\r\nConnection: close\r\nAccept-Encoding: identity\r\n\
     Content-Length: 1\r\nx-a: keep\r\n\r\nb" dropped;
  (* retry eligibility *)
  List.iter (fun (meth, keyed, expected) ->
    let request = Q.make ~meth ~path:"" ?idempotency_key:(if keyed then Some "k" else None) () in
    Alcotest.(check bool) (E.method_label meth) expected (Q.retry_eligible (admitted ~endpoint:wide request)))
    [E.Get, false, true; E.Head, false, true; E.Put, false, true; E.Delete, false, true; E.Options, false, true;
     E.Post, false, false; E.Patch, false, false; E.Post, true, true; E.Patch, true, true];
  let a = admitted ~endpoint:wide (Q.make ~meth:E.Patch ~path:"" ()) in
  Alcotest.(check string) "meth" "PATCH" (E.method_label (Q.meth a));
  Alcotest.(check string) "endpoint" "wide" (E.name (Q.endpoint a))

(* Fix round 1 (amendment E3). Path parameters: servlet-style servers strip
   ";params" from each segment before resolving dot segments, so the decoded
   text before the first ";" must not be ".", ".." or empty. *)
let path_parameters () =
  List.iter (fun path -> refused Q.Path_refused (Q.make ~meth:E.Get ~path ()))
    ["..;"; "..;x"; "..;x/admin"; ".;"; ".;x"; "%2e%2e;x"; "%2E.;"; ".%2e;"; "%2e;"; "a/..;/b"; "a/..;x";
     ".%3b"; "..%3Bx"; "%2e%2e%3bx"; ";"; ";x"; "a/;x/b"; "%3bx"];
  List.iter (fun path -> ignore (admitted (Q.make ~meth:E.Get ~path ())))
    ["a;b"; "a;b=c"; "a/b;v=1/c"; "..a;b"; "a;..;b"; "a;.."]

(* Double encoding: a segment that still holds a valid %XX escape after one
   decode would become a different segment on a double-decoding server. *)
let double_encoding () =
  List.iter (fun path -> refused Q.Path_refused (Q.make ~meth:E.Get ~path ()))
    ["%252e%252e"; "%252E%252E"; "a/%252e%252e/b"; "%252f"; "a%252Fb"; "%255c"; "%2525"; "a%2541b";
     "%25%32%65"; "%2541"; "x%25ff"];
  List.iter (fun path -> ignore (admitted (Q.make ~meth:E.Get ~path ())))
    ["%25"; "100%25"; "a%25zz"; "a%25z1"; "%25g0"; "a%252"; "a%252z"; "%252g"; "%25a"; "%25%25"];
  (* Query values are raw data encoded by the writer, never pre-encoded by
     the application, so a literal "%2e" is sent as "%252e" and decodes once
     to the application's own bytes. *)
  let a = admitted ~endpoint:wide (Q.make ~meth:E.Get ~path:"" ~query:["k", "%2e%2e"] ()) in
  Alcotest.(check bool) "query data is encoded" true
    (String.starts_with ~prefix:"GET /?k=%252e%252e HTTP/1.1\r\n" (Q.wire a ~drop_credentials:false))

(* Decoded bytes must be valid UTF-8: overlong forms, surrogates, code points
   above U+10FFFF and the bytes C0, C1, F5..FF are refused. *)
let utf8 () =
  List.iter (fun path -> refused Q.Path_refused (Q.make ~meth:E.Get ~path ()))
    ["%c0%ae"; "%C0%AE%C0%AE/x"; "%c0%af"; "a%c0%afb"; "%e0%80%ae"; "%e0%80%af"; "%f0%80%80%ae"; "%c1%bf";
     "%ed%a0%80"; "%ed%bf%bf"; "%f4%90%80%80"; "%f5%80%80%80"; "%f8%88%80%80%80"; "%fe"; "%ff"; "%80"; "%bf";
     "%c3"; "%e2%82"; "a%c3b"; "%c3%28"];
  List.iter (fun path -> ignore (admitted (Q.make ~meth:E.Get ~path ())))
    ["caf%C3%A9"; "%c2%80"; "%df%bf"; "%e2%82%ac"; "%ef%bf%bf"; "%ed%9f%bf"; "%ee%80%80"; "%f0%9f%98%80";
     "%f4%8f%bf%bf"]

(* Forwarding headers belong to proxies; application code may not set them,
   in any case, as Plain or as Secret. *)
let forwarding_headers () =
  List.iter (fun name ->
    refused Q.Header_refused (Q.make ~meth:E.Get ~path:"" ~headers:[name, Q.Plain "v"] ());
    refused Q.Header_refused (Q.make ~meth:E.Get ~path:"" ~headers:[name, Q.Secret secret] ()))
    ["Forwarded"; "FORWARDED"; "forwarded"; "Via"; "VIA"; "via"; "X-Forwarded-For"; "x-forwarded-for";
     "X-FORWARDED-HOST"; "X-Forwarded-Proto"; "X-Forwarded-Port"; "X-Forwarded-Prefix"; "X-Forwarded-Anything";
     "x-forwarded-"; "X-Forwarded"];
  ignore (admitted (Q.make ~meth:E.Get ~path:"" ~headers:["X-Forward", Q.Plain "v"; "X-Via", Q.Plain "v";
                                                           "Viability", Q.Plain "v"; "Forwarding", Q.Plain "v"] ()))

(* A secret's bytes must not answer polymorphic comparison or hashing: the
   order of two secrets follows their creation, never their content, equal
   bytes do not make two secrets equal, and their hashes differ. *)
let secret_opacity () =
  let order a b = match compare a b with exception Invalid_argument _ -> None | c -> Some (compare c 0) in
  let pair first second =
    let x = Option.get (Q.secret first) in
    let y = Option.get (Q.secret second) in
    order x y in
  let ascending = pair "aaaa" "zzzz" and descending = pair "zzzz" "aaaa" in
  Alcotest.(check bool) "compare does not follow content" true (ascending = descending);
  let same = List.init 32 (fun _ -> Option.get (Q.secret "same-bytes")) in
  let x = List.nth same 0 and y = List.nth same 1 in
  Alcotest.(check bool) "equal bytes are not equal secrets" false
    (match x = y with exception Invalid_argument _ -> false | b -> b);
  Alcotest.(check bool) "a secret equals itself only by identity" true
    (match compare x x with exception Invalid_argument _ -> true | c -> c = 0);
  let hashes = List.sort_uniq Int.compare (List.map Hashtbl.hash same) in
  Alcotest.(check bool) "hash is not a function of the bytes" true (List.length hashes > 16);
  let table = Hashtbl.create 8 in
  Hashtbl.replace table x ();
  Alcotest.(check bool) "a hash table cannot find a secret by its bytes" false
    (Hashtbl.mem table (Option.get (Q.secret "same-bytes")));
  (* the wire still carries the bytes *)
  Alcotest.(check bool) "wire still writes the secret" true
    (contains (Q.wire (admitted (Q.make ~meth:E.Get ~path:"" ~headers:["authorization", Q.Secret x] ()))
                 ~drop_credentials:false) "authorization: same-bytes\r\n")

(* Fix round 2 (amendment E4). Header-name checks treat "_" as "-":
   CGI/WSGI-style backends map both to the same variable, so an underscore
   spelling of a protected name is refused like its hyphen form. Only "_" is
   mapped: "Authori_zation" is a different name and stays admitted. *)
let header_underscores () =
  List.iter (fun name ->
    refused Q.Header_refused (Q.make ~meth:E.Get ~path:"" ~headers:[name, Q.Plain "v"] ());
    refused Q.Header_refused (Q.make ~meth:E.Get ~path:"" ~headers:[name, Q.Secret secret] ()))
    ["Transfer_Encoding"; "Content_Length"; "content_length"; "Keep_Alive"; "Accept_Encoding"; "Idempotency_Key";
     "Proxy_Authorization"; "Proxy_Connection"; "proxy_"; "X_Forwarded_Host"; "X_Forwarded_For"; "x_forwarded";
     "X_HTTP_Method_Override"; "X_Original_URL"; "X_Real_IP"; "True_Client_IP"; "Client_IP"];
  (* credential names, always-secret and declared, must be Secret *)
  List.iter (fun name -> refused Q.Header_refused (Q.make ~meth:E.Get ~path:"" ~headers:[name, Q.Plain "plain"] ()))
    ["X_Api_Key"; "x_api-key"];
  refused ~endpoint:wide Q.Header_refused (Q.make ~meth:E.Get ~path:"" ~headers:["Proxy_Authorization", Q.Plain "p"] ());
  let underscored = match E.declare ~name:"underscored" ~endpoint_class:E.External ~host:"api.example.test" ~port:443
      ~methods:[E.Get] ~path_prefix:"/" ~credential_headers:["x_token"]
      ~limits ~timeouts ~max_concurrent:1 () with Ok e -> e | Error _ -> assert false in
  refused ~endpoint:underscored Q.Header_refused (Q.make ~meth:E.Get ~path:"" ~headers:["X-Token", Q.Plain "t"] ());
  ignore (admitted ~endpoint:underscored (Q.make ~meth:E.Get ~path:"" ~headers:["X-Token", Q.Secret secret] ()));
  ignore (admitted (Q.make ~meth:E.Get ~path:"" ~headers:["X_Api_Key", Q.Secret secret] ()));
  (* two spellings of one normalised name are a duplicate *)
  refused Q.Header_refused (Q.make ~meth:E.Get ~path:"" ~headers:["X_A", Q.Plain "1"; "x-a", Q.Plain "2"] ());
  ignore (admitted (Q.make ~meth:E.Get ~path:"" ~headers:["Authori_zation", Q.Plain "v"; "X_Trace", Q.Plain "t";
                                                           "X-Custom_Name", Q.Plain "c"] ()));
  (* the wire keeps the application's (lowercased) spelling *)
  Alcotest.(check bool) "underscore spelling on the wire" true
    (contains (Q.wire (admitted (Q.make ~meth:E.Get ~path:"" ~headers:["X_Trace", Q.Plain "t"] ())) ~drop_credentials:false)
       "\r\nx_trace: t\r\n")

(* Method-override, URL-rewrite, host-override and client-IP headers are set
   by proxies or bypass the endpoint's method set and path prefix: refused in
   any case, as Plain or Secret. Near names stay admitted. *)
let override_headers () =
  List.iter (fun name ->
    refused Q.Header_refused (Q.make ~meth:E.Get ~path:"" ~headers:[name, Q.Plain "DELETE"] ());
    refused Q.Header_refused (Q.make ~meth:E.Get ~path:"" ~headers:[name, Q.Secret secret] ()))
    ["X-HTTP-Method-Override"; "x-http-method-override"; "X-HTTP-Method"; "X-Method-Override"; "X-METHOD-OVERRIDE";
     "X-Original-URL"; "x-original-url"; "X-Rewrite-URL"; "X-Original-Host"; "X-Host"; "x-host"; "X-Forwarded-Server";
     "X-Real-IP"; "x-real-ip"; "True-Client-IP"; "X-Client-IP"; "X-Originating-IP"; "CF-Connecting-IP"; "Client-IP";
     "CLIENT-IP"];
  ignore (admitted (Q.make ~meth:E.Get ~path:"" ~headers:
                      ["X-HTTP-Methods", Q.Plain "v"; "X-Method", Q.Plain "v"; "X-Original", Q.Plain "v";
                       "X-Hostname", Q.Plain "v"; "X-Client", Q.Plain "v"; "Client-IPs", Q.Plain "v";
                       "X-Rewrite", Q.Plain "v"; "X-Real", Q.Plain "v"; "IP", Q.Plain "v"] ()))

(* Path segments: "%uXXXX" left after one decode (IIS double decode), a
   dot segment with a decoded trailing space or dot (Windows strips them, so
   "..%20" and "..." become ".."), and decoded Unicode dot, slash and
   backslash look-alikes anywhere in a segment (NFKC and best-fit map them to
   dot, slash and backslash). Other non-ASCII text stays admitted. *)
let path_e4 () =
  List.iter (fun path -> refused Q.Path_refused (Q.make ~meth:E.Get ~path ()))
    [ (* %uXXXX after one decode, any case, before or after ";" *)
      "%25u002e"; "%25U002E"; "%25u002e%25u002e"; "a%25uFF0Eb"; "a/%25u2215/b"; "x;%25u002e"; "%25uabcd";
      (* dot segments with trailing spaces or dots *)
      "..%20"; ".%20"; "..%2e"; "..."; "%2e%2e%2e"; "...."; "..%20%20"; "..%20."; ".%20."; "...;x"; "%2e%2e%2e;x";
      "..%20;x"; "a/..%20/b"; "%20.."; "%20";
      (* look-alikes: one-dot leader, two-dot leader, ellipsis, small and
         fullwidth full stops, division slash, fraction slash, fullwidth
         solidus, reverse solidus operator, small and fullwidth reverse solidus *)
      "%e2%80%a4"; "%e2%80%a5"; "%e2%80%a6"; "%ef%b9%92"; "%ef%bc%8e"; "%e2%88%95"; "%e2%81%84"; "%ef%bc%8f";
      "%e2%a7%b5"; "%ef%b9%a8"; "%ef%bc%bc"; "%ef%bc%8e%ef%bc%8e"; "%e2%80%a4%e2%80%a4"; "..%ef%bc%8f";
      "a%E2%80%A5b"; "a;%ef%bc%8e"; "x/%ef%bc%8fadmin";
      (* R-M3: the split is on the first ";", and the escape and UTF-8 checks
         cover the whole segment, parameters included *)
      "..;a;b"; "a;%252e"; "a;%c0%ae" ];
  List.iter (fun path -> ignore (admitted (Q.make ~meth:E.Get ~path ())))
    [ "%25u00"; "%25u002"; "%25uzzzz"; "%25u002g"; "a%25u"; "a%20"; "a."; "a.%20"; "..a"; ".a"; "a..";
      (* Arabic and CJK segments; neighbours of the look-alikes *)
      "%D9%85%D8%B1%D8%AD%D8%A8%D8%A7"; "%E6%97%A5%E6%9C%AC/%E8%AA%9E"; "%e2%80%a3"; "%e2%80%a7"; "%ef%bc%8d";
      "%ef%bc%90"; "%e2%88%94"; "%e2%81%83"; "%ef%b9%91"; "%ef%b9%a9"; "%c2%b7"; "caf%C3%A9;v=%E6%97%A5" ]

(* E5: U+FE30 (presentation two-dot leader) and U+FE19 (presentation
   vertical ellipsis) become ".." and "..." under NFKC, like U+2025 and
   U+2026. Their code-point neighbours stay admitted. *)
let path_e5 () =
  List.iter (fun path -> refused Q.Path_refused (Q.make ~meth:E.Get ~path ()))
    [ "%ef%b8%b0"; "%EF%B8%B0"; "%ef%b8%99"; "%EF%B8%99"; "a%ef%b8%b0b"; "x;%ef%b8%99"; "a/%ef%b8%b0/b";
      "%ef%b8%b0%ef%b8%b0"; "..%ef%b8%99" ];
  List.iter (fun path -> ignore (admitted (Q.make ~meth:E.Get ~path ())))
    [ "%ef%b8%af"; "%ef%b8%b1"; "%ef%b8%98"; "%ef%b8%9a"; "a%ef%b8%b2b" ]

(* outbound-03 Task 1: the description of a request says what the wire carries,
   but for the bytes of the secrets. *)
module D = Q.Recorded

let sentinel = "s3cr3t-sentinel"

(* The method, target, headers and body of wire bytes. *)
let parsed text =
  let rec head from lines =
    let stop = String.index_from text from '\r' in
    let next = stop + 2 in
    if stop = from then List.rev lines, String.sub text next (String.length text - next)
    else head next (String.sub text from (stop - from) :: lines) in
  let lines, body = head 0 [] in
  let header line =
    let colon = String.index line ':' in
    String.sub line 0 colon, String.sub line (colon + 2) (String.length line - colon - 2) in
  match String.split_on_char ' ' (List.hd lines) with
  | [meth; target; "HTTP/1.1"] -> meth, target, List.map header (List.tl lines), body
  | _ -> Alcotest.fail "request line"

let describes name a ~drop_credentials =
  let described = Q.recorded a ~drop_credentials in
  let meth, target, headers, body = parsed (Q.wire a ~drop_credentials) in
  let own = ["Host"; "Connection"; "Accept-Encoding"; "Content-Length"; "Idempotency-Key"] in
  let caller = List.filter (fun (name, _) -> not (List.mem name own)) headers in
  let shown (name, value) = name, match value with D.Plain text -> text | D.Redacted -> "(redacted)" in
  Alcotest.(check string) (name ^ ": method") meth (E.method_label (D.meth described));
  Alcotest.(check string) (name ^ ": target") target (D.target described);
  Alcotest.(check (list (pair string string))) (name ^ ": headers")
    (List.map (fun (name, value) -> name, if value = sentinel then "(redacted)" else value) caller)
    (List.map shown (D.headers described));
  Alcotest.(check bool) (name ^ ": key") (List.mem_assoc "Idempotency-Key" headers) (D.keyed described);
  Alcotest.(check string) (name ^ ": body") body (D.body described);
  described

let redirecting = match E.declare ~name:"target" ~endpoint_class:E.External ~host:"other.example.test" ~port:443
    ~methods:[E.Get; E.Head; E.Post; E.Put; E.Patch; E.Delete; E.Options] ~path_prefix:"/v2/"
    ~limits ~timeouts ~max_concurrent:1 () with Ok e -> e | Error _ -> assert false

let recorded () =
  let headers = ["Authorization", Q.Secret secret; "X-Any-Name", Q.Secret secret; "X-Trace", Q.Plain "t1";
                 "Content-Type", Q.Plain "a/b"; "X-Empty", Q.Plain ""] in
  List.iter (fun meth ->
    List.iter (fun body ->
      List.iter (fun query ->
        List.iter (fun idempotency_key ->
          let a = admitted ~endpoint:wide (Q.make ~meth ~path:"a%20b" ~query ~headers ~body ?idempotency_key ()) in
          let name = String.concat " " [E.method_label meth; body; string_of_int (List.length query)] in
          let both name a =
            let kept = describes name a ~drop_credentials:false in
            let dropped = describes (name ^ ", dropped") a ~drop_credentials:true in
            Alcotest.(check int) (name ^ ": two secrets fewer") 2
              (List.length (D.headers kept) - List.length (D.headers dropped)) in
          both name a;
          List.iter (fun status ->
            match Q.redirect a ~target:redirecting ~path:"/v2/next" ~query:(Some "p=%41&q") ~status with
            | Ok next -> both (Printf.sprintf "%s after %d" name status) next
            | Error _ -> Alcotest.fail "redirect") [301; 302; 303; 307; 308])
          [None; Some "key-1"]) [[]; ["q", "x y"; "k", "&"]]) [""; "{}"])
    [E.Get; E.Head; E.Post; E.Put; E.Patch; E.Delete; E.Options]

(* Every byte that a value leads to, also through objects and closures. *)
let reachable value = Marshal.to_string value [Marshal.Closures]

let recorded_secrets () =
  let body = "b0dy" and key = "k3y-sentinel" in
  let request = Q.make ~meth:E.Post ~path:"" ~headers:["authorization", Q.Secret secret; "x-other", Q.Secret secret]
      ~body ~idempotency_key:key () in
  let a = admitted request in
  Alcotest.(check bool) "control: the request leads to the secret" true (contains (reachable a) sentinel);
  List.iter (fun drop_credentials ->
    let described = Q.recorded a ~drop_credentials in
    let bytes = reachable described in
    Alcotest.(check bool) "control: the description leads to its body" true (contains bytes body);
    Alcotest.(check bool) "no secret" false (contains bytes sentinel);
    Alcotest.(check bool) "no idempotency key" false (contains bytes key);
    (* What a structural dump sees: objects are opaque to it. *)
    let rec dump value =
      if Obj.is_int value then ""
      else if Obj.tag value = Obj.string_tag then Obj.obj value ^ "\n"
      else if Obj.tag value < Obj.lazy_tag then
        String.concat "" (List.init (Obj.size value) (fun i -> dump (Obj.field value i)))
      else "" in
    let dumped = dump (Obj.repr described) in
    Alcotest.(check bool) "control: a dump shows the target" true (contains dumped "/v1/");
    Alcotest.(check bool) "a dump shows no body" false (contains dumped body)) [false; true]

let () = Alcotest.run "outbound-request"
  [ "request", [ Alcotest.test_case "admission" `Quick admission; Alcotest.test_case "wire" `Quick wire;
                 Alcotest.test_case "admission (strict)" `Quick admission_strict;
                 Alcotest.test_case "secrets" `Quick secrets; Alcotest.test_case "wire (strict)" `Quick wire_strict ];
    "fix round 1 (E3)", [ Alcotest.test_case "path parameters" `Quick path_parameters;
                          Alcotest.test_case "double encoding" `Quick double_encoding;
                          Alcotest.test_case "utf-8" `Quick utf8;
                          Alcotest.test_case "forwarding headers" `Quick forwarding_headers;
                          Alcotest.test_case "secret opacity" `Quick secret_opacity ];
    "fix round 2 (E4)", [ Alcotest.test_case "header underscores" `Quick header_underscores;
                          Alcotest.test_case "override headers" `Quick override_headers;
                          Alcotest.test_case "path segments" `Quick path_e4 ];
    "recorded", [ Alcotest.test_case "as on the wire" `Quick recorded;
                  Alcotest.test_case "without secrets" `Quick recorded_secrets ];
    "carry-over (E5)", [ Alcotest.test_case "presentation-form dots" `Quick path_e5 ] ]
