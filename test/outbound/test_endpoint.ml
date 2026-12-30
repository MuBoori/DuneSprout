module E = Framework_outbound_internal.Endpoint
module R = Framework_outbound_internal.Registry

let limits = E.{ max_request_body = 65536; max_response_head = 8192; max_response_headers = 64;
                 max_response_body = 1_048_576 }
let timeouts = E.{ resolve_ms = 2000; connect_ms = 2000; handshake_ms = 3000; idle_ms = 2000; total_ms = 10000 }

let declare ?(endpoint_class = E.External) ?(host = "api.example.test") ?(port = 443) ?(methods = [E.Get])
    ?(path_prefix = "/v1/") ?(name = "status-api") ?credential_headers ?redirects ?retries
    ?(max_concurrent = 4) ?(limits = limits) ?(timeouts = timeouts) () =
  E.declare ~name ~endpoint_class ~host ~port ~methods ~path_prefix ?credential_headers ~limits ~timeouts
    ?redirects ?retries ~max_concurrent ()

let refused expected = function
  | Error e when e = expected -> ()
  | Error _ -> Alcotest.fail "wrong refusal"
  | Ok _ -> Alcotest.fail "declared"

let ok = function Ok v -> v | Error _ -> Alcotest.fail "refused"

let ip_literals () =
  List.iter (fun host -> refused E.Ip_literal_host (declare ~host ()))
    ["127.0.0.1"; "::1"; "[::1]"; "2130706433"; "0x7f.1"; "127.1"; "0x7f000001"; "1.2.3.4"; "fd00:ec2::254";
     (* E2: WHATWG "ends in a number" -- last label all-decimal or 0x-prefixed hex (bare 0x included) *)
     "0x"; "0X"; "1.2.3.0x"; "0x.0x.0x.0x"; "0x7f.0x"; "1.0x"; "a.0x10"; "a.0XFF"; "a.123"; "api.example.0"]

let invalid_hosts () =
  List.iter (fun host -> refused E.Invalid_host (declare ~host ()))
    [""; "a..b"; "-a.test"; "a-.test"; "a_b.test"; "api.test."; "x" ^ String.make 63 'y' ^ ".test";
     String.concat "." (List.init 64 (fun _ -> "abcd"))]

let numeric_lookalikes_accepted () =
  List.iter (fun host -> ignore (ok (declare ~host ())))
    ["a.b1"; "x0x.example"; "a.0xg"; "a.1x"; "0x.example"; "123.example"; "a.x0"]

let punycode () =
  List.iter (fun host -> refused E.Invalid_host (declare ~host ()))
    ["xn--zz.test"; "xn--abc-.test"; "xn--.test"; "xn---kva.test"; "xn--bcher-kva9.test"; "xn--a.test";
     "a.xn--zzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzz";
     (* Noncharacters: U+FDD0, U+FFFE and U+1FFFE. *)
     "xn--266c.test"; "xn--0n7c.test"; "xn--h50i.test";
     (* After a valid delta (u-umlaut), a long run of the highest digit drives the
        next delta past the 2^40 cap; without the cap the 63-bit sum wraps to a
        negative code point that the C1/noncharacter test would let through. *)
     "xn--bcher-kva999999999999999999c.test"];
  Alcotest.(check string) "a-label" "xn--bcher-kva.test" (E.host (ok (declare ~host:"XN--BCHER-KVA.TEST" ())));
  Alcotest.(check string) "astral" "xn--ls8h.example" (E.host (ok (declare ~host:"xn--ls8h.example" ())));
  Alcotest.(check string) "non-ascii only" "api.xn--hxargifdar" (E.host (ok (declare ~host:"api.xn--hxargifdar" ())))

let normalized () =
  Alcotest.(check string) "host" "api.example.test" (E.host (ok (declare ~host:"API.Example.TEST" ())));
  Alcotest.(check string) "single label" "localhost" (E.host (ok (declare ~host:"localhost" ())))

let bounds () =
  refused E.Invalid_name (declare ~name:"Bad Name" ());
  refused E.Invalid_port (declare ~port:0 ());
  refused E.Invalid_port (declare ~port:65536 ());
  refused E.Invalid_methods (declare ~methods:[] ());
  refused E.Invalid_methods (declare ~methods:[E.Get; E.Get] ());
  refused E.Invalid_path_prefix (declare ~path_prefix:"v1/" ());
  refused E.Invalid_path_prefix (declare ~path_prefix:"/v1/../" ());
  refused E.Invalid_path_prefix (declare ~path_prefix:"/v1%2f/" ());
  refused E.Invalid_credential_header (declare ~credential_headers:["Host"] ());
  refused E.Invalid_credential_header (declare ~credential_headers:["x key"] ());
  refused E.Invalid_redirect_policy (declare ~redirects:(E.Follow_declared {max_hops = 0}) ());
  refused E.Invalid_retry_policy
    (declare ~retries:(E.Retry {attempts = 2; base_backoff_ms = 10; max_backoff_ms = 100; retry_statuses = [200]}) ());
  refused E.Invalid_concurrency (declare ~max_concurrent:0 ());
  refused E.Invalid_ranges (declare ~endpoint_class:(E.Internal []) ());
  Alcotest.(check bool) "non-canonical range" true (E.range "10.0.0.1/8" = None);
  Alcotest.(check bool) "canonical range" true (E.range "10.0.0.0/8" <> None)

let some_range text = match E.range text with Some r -> r | None -> Alcotest.fail ("range " ^ text)

let ranges () =
  let label text = E.range_label (some_range text) in
  List.iter (fun (text, expected) -> Alcotest.(check string) text expected (label text))
    [ "10.0.0.0/8", "10.0.0.0/8";
      "FD12:3456::/32", "fd12:3456::/32";
      "fd12:3456:0:0:0:0:0:0/32", "fd12:3456::/32";
      "::/1", "::/1";
      "0:0:0:0:0:0:0:1/128", "::1/128";
      "2001:db8:0:0:1:0:0:1/128", "2001:db8::1:0:0:1/128";
      "2001:0db8:0:1:1:1:1:1/128", "2001:db8:0:1:1:1:1:1/128";
      "2001:db8:0:0:0:1:0:0/128", "2001:db8::1:0:0/128";
      "2001:DB8:0:0:1:0:0:0/128", "2001:db8:0:0:1::/128";
      "fe80::/10", "fe80::/10" ];
  refused E.Invalid_ranges (declare ~endpoint_class:(E.Internal [some_range "10.0.0.0/8"; some_range "10.0.0.0/8"]) ());
  refused E.Invalid_ranges
    (declare ~endpoint_class:(E.Internal [some_range "fd12::/16"; some_range "FD12:0::/16"]) ());
  ignore (ok (declare ~endpoint_class:(E.Internal [some_range "10.0.0.0/8"; some_range "10.0.0.0/16"]) ()))

(* Amendment 2: internal ranges wider than /8 (IPv4) or /32 (IPv6) are refused at
   declaration, and a range that is exactly one metadata address is refused too. *)
let range_width () =
  let internal texts = declare ~endpoint_class:(E.Internal (List.map some_range texts)) () in
  List.iter (fun texts -> ignore (ok (internal texts)))
    [ ["10.0.0.0/8"]; ["fd12::/32"]; ["10.0.0.0/8"; "fd12::/32"]; ["169.254.0.0/16"]; ["fd00:ec2::/32"];
      ["169.254.169.253/32"]; ["fd00:ec2::253/128"];
      (* Wider ranges starting at a metadata address declare; admission refuses the address itself. *)
      ["169.254.169.254/31"]; ["fd00:ec2::254/127"]; ["100.100.100.200/31"]; ["100.100.0.0/16"];
      ["100.100.100.201/32"];
      (* Boundaries next to the IPv4-embedding prefixes (I-A): none of these overlaps one. *)
      ["::1:0:0:0/96"]; ["::fffe:0:0/96"]; ["::1:0:0/96"]; ["64:ff9b:0:1::/64"]; ["64:ff9b:2::/48"];
      ["64:ff9a:ffff::/48"]; ["2001:db8::/32"]; ["2003::/32"]; ["2001:ffff::/32"] ];
  List.iter (fun texts -> refused E.Invalid_ranges (internal texts))
    [ ["10.0.0.0/7"]; ["fd12::/31"]; ["0.0.0.0/1"]; ["::/1"]; ["10.0.0.0/8"; "fd12::/31"];
      ["fd12::/32"; "10.0.0.0/7"]; ["169.254.169.254/32"]; ["fd00:ec2::254/128"];
      ["10.0.0.0/8"; "169.254.169.254/32"];
      (* Amendment 2 (Alibaba Cloud metadata). *)
      ["100.100.100.200/32"]; ["10.0.0.0/8"; "100.100.100.200/32"] ]

(* I-A (controller clarification of Amendment 2): an IPv6 range that overlaps an
   IPv4-embedding prefix is refused, so the /8 IPv4 limit cannot be bypassed
   through IPv6. Overlap means either range contains the other. *)
let embedding_ranges () =
  let internal texts = declare ~endpoint_class:(E.Internal (List.map some_range texts)) () in
  List.iter (fun texts -> refused E.Invalid_ranges (internal texts))
    [ (* the prefixes themselves *)
      ["::/96"]; ["::ffff:0:0/96"]; ["::ffff:0:0:0/96"]; ["64:ff9b::/96"]; ["64:ff9b:1::/48"]; ["2002::/32"];
      (* wider ranges that contain one *)
      ["::/32"]; ["64:ff9b::/32"]; ["::/64"]; ["64:ff9b::/48"];
      ["64:ff9b::/64"];
      (* wider ranges that contain one without starting at its network and overlap no other:
         ::fffe:0:0/95 contains ::ffff:0:0/96, ::fffe:0:0:0/79 contains ::ffff:0:0:0/96 *)
      ["::fffe:0:0/95"]; ["::fffe:0:0:0/79"];
      (* narrower ranges inside one *)
      ["::ffff:a00:0/104"]; ["::ffff:a00:1/128"]; ["::a00:0/104"]; ["::/128"];
      ["::ffff:0:a00:0/104"]; ["64:ff9b::a00:0/104"]; ["64:ff9b:1:ff00::/56"]; ["64:ff9b:1::a00:0/104"];
      ["2002:a00::/24"]; ["2002:ffff::/32"]; ["2002:a9fe:a9fe::/48"]; ["::ffff:a9fe:a9fe/128"];
      (* one refused range refuses the declaration *)
      ["10.0.0.0/8"; "::ffff:a00:0/104"]; ["fd12::/32"; "64:ff9b::/96"] ]

(* Fix round 4, I-1 option (a): exactly ::1/128 (IPv6 loopback, never unwrapped
   to IPv4) is carved out of the ::/96 overlap refusal, so a dual-stack
   "localhost" can be declared with 127.0.0.0/8 and ::1/128. Every other range
   overlapping an embedding prefix stays refused, including the ranges that
   contain ::1 and :: or another compatible address. *)
let ipv6_loopback_range () =
  let internal texts = declare ~endpoint_class:(E.Internal (List.map some_range texts)) () in
  List.iter (fun texts -> ignore (ok (internal texts)))
    [ ["::1/128"]; ["127.0.0.0/8"; "::1/128"]; ["::1/128"; "127.0.0.0/8"]; ["::1/128"; "fd12::/32"] ];
  List.iter (fun texts -> refused E.Invalid_ranges (internal texts))
    [ ["::/128"]; ["::/127"]; ["::/126"]; ["::2/128"]; ["::2/127"]; ["::3/128"]; ["::100/128"];
      ["::1:0/112"]; ["::1/128"; "::/128"]; ["::1/128"; "::ffff:7f00:0/104"]; ["::1/128"; "::7f00:0/104"] ]

(* Fix round 4: dialling an address in 0.0.0.0/8 reaches the local host on Linux
   and macOS, so no internal range may overlap 0.0.0.0/8. *)
let this_network_ranges () =
  let internal texts = declare ~endpoint_class:(E.Internal (List.map some_range texts)) () in
  List.iter (fun texts -> ignore (ok (internal texts))) [ ["1.0.0.0/8"]; ["1.0.0.0/32"]; ["127.0.0.0/8"] ];
  List.iter (fun texts -> refused E.Invalid_ranges (internal texts))
    [ ["0.0.0.0/8"]; ["0.0.0.0/16"]; ["0.1.0.0/16"]; ["0.0.0.0/32"]; ["0.0.0.1/32"]; ["0.255.255.255/32"];
      ["0.128.0.0/9"]; ["10.0.0.0/8"; "0.0.0.0/8"]; ["0.0.0.0/24"; "127.0.0.0/8"] ]

let limit_bounds () =
  let with_limits f = declare ~limits:(f limits) () in
  List.iter (fun f -> refused E.Invalid_limits (with_limits f))
    E.[ (fun l -> { l with max_request_body = -1 }); (fun l -> { l with max_request_body = 16 * 1024 * 1024 + 1 });
        (fun l -> { l with max_response_head = 255 }); (fun l -> { l with max_response_head = 65537 });
        (fun l -> { l with max_response_headers = 0 }); (fun l -> { l with max_response_headers = 257 });
        (fun l -> { l with max_response_body = -1 }); (fun l -> { l with max_response_body = 64 * 1024 * 1024 + 1 }) ];
  List.iter (fun f -> ignore (ok (with_limits f)))
    E.[ (fun l -> { l with max_request_body = 0 }); (fun l -> { l with max_request_body = 16 * 1024 * 1024 });
        (fun l -> { l with max_response_head = 256 }); (fun l -> { l with max_response_head = 65536 });
        (fun l -> { l with max_response_headers = 1 }); (fun l -> { l with max_response_headers = 256 });
        (fun l -> { l with max_response_body = 0 }); (fun l -> { l with max_response_body = 64 * 1024 * 1024 }) ]

let timeout_bounds () =
  let with_timeouts f = declare ~timeouts:(f timeouts) () in
  List.iter (fun f -> refused E.Invalid_timeouts (with_timeouts f))
    E.[ (fun t -> { t with resolve_ms = 0 }); (fun t -> { t with connect_ms = 0 }); (fun t -> { t with handshake_ms = 0 });
        (fun t -> { t with idle_ms = 0 }); (fun t -> { t with total_ms = 0 }); (fun t -> { t with idle_ms = 600_001 });
        (fun t -> { t with total_ms = 600_001 }); (fun t -> { t with handshake_ms = 10_001 });
        (fun t -> { t with resolve_ms = 10_001 }); (fun t -> { t with connect_ms = 10_001 }) ];
  List.iter (fun f -> ignore (ok (with_timeouts f)))
    E.[ (fun t -> { t with handshake_ms = 10_000 }); (fun t -> { t with idle_ms = 600_000; total_ms = 600_000 });
        (fun _ -> { resolve_ms = 1; connect_ms = 1; handshake_ms = 1; idle_ms = 1; total_ms = 1 }) ]

let credentials () =
  Alcotest.(check (list string)) "always secret" ["authorization"; "cookie"; "proxy-authorization"; "x-api-key"]
    (E.credential_headers (ok (declare ~credential_headers:["X-Api-Key"] ())))

(* E5: declared credential names are normalised like request header names
   ([_] read as [-]), so an underscore spelling is the same secret header and
   an underscore spelling of a framework-owned header is refused. *)
let credentials_e5 () =
  let names declared = E.credential_headers (ok (declare ~credential_headers:declared ())) in
  Alcotest.(check (list string)) "underscore" ["authorization"; "cookie"; "proxy-authorization"; "x-api-key"]
    (names ["X_Api_Key"]);
  Alcotest.(check (list string)) "merged" ["authorization"; "cookie"; "proxy-authorization"; "x-api-key"]
    (names ["x_api_key"; "X-Api-Key"; "X_API-KEY"]);
  Alcotest.(check (list string)) "always secret" ["authorization"; "cookie"; "proxy-authorization"]
    (names ["Proxy_Authorization"]);
  List.iter (fun n -> refused E.Invalid_credential_header (declare ~credential_headers:[n] ()))
    ["Content_Length"; "Transfer_Encoding"; "Idempotency_Key"; "Keep_Alive"; "Accept_Encoding"]

let registry () =
  let a = ok (declare ~name:"b-api" ()) and b = ok (declare ~name:"a-api" ()) in
  (match R.make [] with Error R.Empty -> () | _ -> Alcotest.fail "empty");
  (match R.make [a; a] with Error R.Duplicate_name -> () | _ -> Alcotest.fail "duplicate");
  let registry = match R.make [a; b] with Ok r -> r | Error _ -> Alcotest.fail "registry" in
  Alcotest.(check (list string)) "order" ["a-api"; "b-api"] (List.map E.name (R.endpoints registry));
  let many n = List.init n (fun i -> ok (declare ~name:(Printf.sprintf "api-%02d" i) ())) in
  (match R.make (many 65) with Error R.Too_many -> () | _ -> Alcotest.fail "too many");
  (match R.make (many 64) with Ok r -> Alcotest.(check int) "64" 64 (List.length (R.endpoints r))
                              | Error _ -> Alcotest.fail "64 refused");
  Alcotest.(check bool) "identity" false (R.registered registry (ok (declare ~name:"a-api" ())));
  Alcotest.(check string) "manifest"
    {|[{"name":"a-api","class":"external","ranges":[],"scheme":"https","host":"api.example.test","port":443,"methods":["GET"],"path_prefix":"/v1/","credential_headers":["authorization","cookie","proxy-authorization"],"limits":{"max_request_body":65536,"max_response_head":8192,"max_response_headers":64,"max_response_body":1048576},"timeouts_ms":{"resolve":2000,"connect":2000,"handshake":3000,"idle":2000,"total":10000},"redirects":{"policy":"refuse"},"retries":{"policy":"none"},"max_concurrent":4},{"name":"b-api","class":"external","ranges":[],"scheme":"https","host":"api.example.test","port":443,"methods":["GET"],"path_prefix":"/v1/","credential_headers":["authorization","cookie","proxy-authorization"],"limits":{"max_request_body":65536,"max_response_head":8192,"max_response_headers":64,"max_response_body":1048576},"timeouts_ms":{"resolve":2000,"connect":2000,"handshake":3000,"idle":2000,"total":10000},"redirects":{"policy":"refuse"},"retries":{"policy":"none"},"max_concurrent":4}]|}
    (Yojson.Basic.to_string (R.manifest registry));
  let internal = ok (declare ~name:"vault" ~host:"vault.internal.test"
                       ~endpoint_class:(E.Internal [some_range "FD12:3456:0:0::/32"; some_range "10.0.0.0/8"]) ()) in
  let r = match R.make [internal] with Ok r -> r | Error _ -> Alcotest.fail "internal registry" in
  match R.manifest r with
  | `List [`Assoc fields] ->
      Alcotest.(check string) "internal ranges RFC 5952" {|["fd12:3456::/32","10.0.0.0/8"]|}
        (Yojson.Basic.to_string (List.assoc "ranges" fields))
  | _ -> Alcotest.fail "manifest shape"

let () =
  Alcotest.run "outbound-endpoint"
    [ "host", [ Alcotest.test_case "ip literals refused (S4)" `Quick ip_literals;
                Alcotest.test_case "invalid names" `Quick invalid_hosts;
                Alcotest.test_case "numeric look-alike names accepted" `Quick numeric_lookalikes_accepted;
                Alcotest.test_case "punycode A-labels" `Quick punycode;
                Alcotest.test_case "normalized" `Quick normalized ];
      "declaration", [ Alcotest.test_case "bounds" `Quick bounds;
                       Alcotest.test_case "internal ranges" `Quick ranges;
                       Alcotest.test_case "internal range width" `Quick range_width;
                       Alcotest.test_case "IPv4-embedding ranges refused (I-A)" `Quick embedding_ranges;
                       Alcotest.test_case "::1/128 carve-out (I-1)" `Quick ipv6_loopback_range;
                       Alcotest.test_case "0.0.0.0/8 ranges refused" `Quick this_network_ranges;
                       Alcotest.test_case "limits bounds" `Quick limit_bounds;
                       Alcotest.test_case "timeouts bounds" `Quick timeout_bounds;
                       Alcotest.test_case "credential headers" `Quick credentials;
                       Alcotest.test_case "credential names (E5)" `Quick credentials_e5 ];
      "registry", [ Alcotest.test_case "explicit registration" `Quick registry ] ]
