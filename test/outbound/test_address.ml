module A = Framework_outbound_internal.Address
module E = Framework_outbound_internal.Endpoint

let raw text = match E.parse_address text with Some r -> r | None -> Alcotest.failf "bad vector %s" text
let label = function None -> "public" | Some c -> A.category_label c

let vectors = [
  "127.0.0.1", "loopback"; "::1", "loopback"; "10.1.2.3", "private"; "172.16.0.1", "private";
  "172.31.255.255", "private"; "192.168.1.1", "private"; "169.254.1.1", "link_local"; "fe80::1", "link_local";
  "100.64.0.1", "cgnat"; "100.127.255.254", "cgnat"; "169.254.169.254", "metadata"; "fd00:ec2::254", "metadata";
  "224.0.0.1", "multicast"; "ff02::1", "multicast"; "240.0.0.1", "reserved"; "255.255.255.255", "reserved";
  "192.0.0.8", "reserved"; "0.0.0.0", "unspecified"; "0.1.2.3", "unspecified"; "::", "unspecified";
  "192.0.2.1", "documentation"; "198.51.100.1", "documentation"; "203.0.113.1", "documentation";
  "2001:db8::1", "documentation"; "3fff::1", "documentation"; "198.18.0.1", "benchmarking";
  "198.19.255.255", "benchmarking"; "2001:2::1", "benchmarking"; "fc00::1", "unique_local"; "fd12::1", "unique_local";
  (* IPv4-mapped, written in hex because parse_address takes no dotted IPv6 form:
     ::ffff:7f00:1 = ::ffff:127.0.0.1, ::ffff:a00:1 = ::ffff:10.0.0.1,
     ::ffff:a9fe:a9fe = ::ffff:169.254.169.254, ::ffff:101:101 = ::ffff:1.1.1.1 *)
  "::ffff:7f00:1", "loopback"; "::ffff:a00:1", "private"; "::ffff:a9fe:a9fe", "metadata";
  "64:ff9b::a00:1", "private"; "64:ff9b::7f00:1", "loopback"; "2002:c0a8:101::1", "private";
  "2002:a9fe:a9fe::1", "metadata"; "64:ff9b:1::1", "reserved"; "2001::1", "reserved"; "100::1", "reserved";
  "::7f00:1", "reserved"; "fec0::1", "reserved"; "4000::1", "reserved";
  "1.1.1.1", "public"; "2606:4700::1111", "public"; "::ffff:101:101", "public"; "64:ff9b::101:101", "public";
  "172.32.0.1", "public"; "100.128.0.1", "public";
  (* Guards added in mutation analysis: range boundaries and Teredo (2001::/32, inside 2001::/23). *)
  "192.88.99.1", "reserved"; "239.255.255.255", "multicast"; "2001:0:4136:e378::1", "reserved";
  "2001:1ff::1", "reserved"; "2001:200::1", "public"; "172.15.255.255", "public"; "100.63.255.255", "public";
  (* M1: 3fff::/20 is documentation (RFC 9637); the rest of 3ff0::/12 (the returned 6bone 3ffe::/16,
     RFC 3701, and unallocated space) stays refused as reserved, so narrowing to /20 is caught. *)
  "3fff:fff:ffff::1", "documentation"; "3fff:1000::1", "reserved"; "3ffe::1", "reserved"; "3ff0::1", "reserved";
  "3fef:ffff::1", "public";
  (* M6: all of 2002::/16 (6to4, deprecated by RFC 7526) is refused; a refused embedded IPv4 keeps its
     category, any other embedded IPv4 is reserved. 2002:101:101:: embeds 1.1.1.1. *)
  "2002:101:101::1", "reserved"; "2002::", "unspecified"; "2002:ffff:ffff::1", "reserved";
  "2001:ffff:ffff::1", "public"; "2003::1", "public";
  (* Amendment 2 + controller clarification: Alibaba Cloud's 100.100.100.200 is metadata (inside
     CGNAT), and every embedded form of a metadata IPv4 address is metadata: IPv4-compatible
     (::/96), mapped, SIIT (::ffff:0:0:0/96), NAT64 well-known, NAT64 local-use 64:ff9b:1::/48 in
     each RFC 6052 layout (/48, /56, /64, /96) and 6to4. a9fe:a9fe = 169.254.169.254,
     6464:64c8 = 100.100.100.200. *)
  "100.100.100.200", "metadata"; "100.100.100.199", "cgnat"; "100.100.100.201", "cgnat";
  "::a9fe:a9fe", "metadata"; "::ffff:0:a9fe:a9fe", "metadata"; "::ffff:0:a00:1", "reserved";
  "64:ff9b:1:a9fe:a9:fe00::", "metadata"; "64:ff9b:1:a9:fe:a9fe::", "metadata";
  "64:ff9b:1:0:a9:fea9:fe00:0", "metadata"; "64:ff9b:1::a9fe:a9fe", "metadata";
  "::6464:64c8", "metadata"; "::ffff:6464:64c8", "metadata"; "::ffff:0:6464:64c8", "metadata";
  "64:ff9b::6464:64c8", "metadata"; "64:ff9b:1:6464:64:c800::", "metadata"; "64:ff9b:1:64:64:64c8::", "metadata";
  "64:ff9b:1:0:64:6464:c800:0", "metadata"; "64:ff9b:1::6464:64c8", "metadata"; "2002:6464:64c8::1", "metadata";
  "::ffff:6464:64c9", "cgnat"; "64:ff9b::6464:64c9", "cgnat" ]

let classification () =
  List.iter (fun (text, expected) ->
    Alcotest.(check string) text expected (label (A.classify_external (raw text)))) vectors

(* Raw input that is neither 4 nor 16 bytes is never public. *)
let malformed_raw () =
  List.iter (fun raw -> Alcotest.(check string) "malformed" "reserved" (label (A.classify_external raw)))
    [""; "\001\001\001"; String.make 5 '\001'; String.make 15 '\001'; String.make 17 '\001']

let mixed_answers () =
  match A.admit E.External [raw "1.1.1.1"; raw "10.0.0.1"] with
  | Error A.Private -> ()
  | _ -> Alcotest.fail "a mixed answer must be refused as a whole"

let internal_ranges () =
  let ranges = List.filter_map E.range ["10.20.0.0/16"; "fd12:3456::/32"] in
  (match A.admit (E.Internal ranges) [raw "10.20.3.4"; raw "fd12:3456::9"] with
   | Ok first -> Alcotest.(check string) "first" "10.20.3.4" (A.to_text first)
   | Error _ -> Alcotest.fail "in range");
  (match A.admit (E.Internal ranges) [raw "10.20.3.4"; raw "10.21.0.1"] with
   | Error A.Outside_declared_range -> ()
   | _ -> Alcotest.fail "out of range")

(* Amendment 2: cloud metadata addresses are refused for internal endpoints even
   inside a declared range, in every embedded form (canonical, IPv4-compatible,
   mapped, SIIT, NAT64 well-known and local-use, 6to4). Any refused address
   refuses the whole answer. *)
let admit texts ranges = A.admit (E.Internal (List.filter_map E.range ranges)) (List.map raw texts)

let internal_metadata () =
  let admitted ?expect texts ranges = match admit texts ranges with
    | Ok first ->
        let expect = match expect with Some e -> e | None -> A.to_text (raw (List.hd texts)) in
        Alcotest.(check string) "first" expect (A.to_text first)
    | Error c -> Alcotest.failf "%s refused as %s" (String.concat "," texts) (A.category_label c) in
  let metadata texts ranges = match admit texts ranges with
    | Error A.Metadata -> ()
    | Error c -> Alcotest.failf "%s refused as %s" (String.concat "," texts) (A.category_label c)
    | Ok _ -> Alcotest.failf "%s admitted" (String.concat "," texts) in
  admitted ["169.254.1.1"] ["169.254.0.0/16"];
  admitted ["169.254.169.253"] ["169.254.0.0/16"];
  metadata ["169.254.169.254"] ["169.254.0.0/16"];
  metadata ["169.254.169.254"] ["169.0.0.0/8"];
  metadata ["169.254.1.1"; "169.254.169.254"] ["169.254.0.0/16"];
  metadata ["169.254.169.254"; "169.254.1.1"] ["169.254.0.0/16"];
  admitted ["fd00:ec2::253"] ["fd00:ec2::/32"];
  metadata ["fd00:ec2::254"] ["fd00:ec2::/32"];
  metadata ["fd00:ec2::1"; "fd00:ec2::254"] ["fd00:ec2::/32"];
  (* ::ffff:a9fe:a9fe = ::ffff:169.254.169.254; ::ffff:a9fe:101 = ::ffff:169.254.1.1 *)
  admitted ~expect:"169.254.1.1" ["::ffff:a9fe:101"] ["169.254.0.0/16"];
  admitted ~expect:"169.254.1.1" ["64:ff9b::a9fe:101"] ["169.254.0.0/16"];
  List.iter (fun form -> metadata [form] ["169.254.0.0/16"]; metadata ["169.254.1.1"; form] ["169.254.0.0/16"])
    [ "::a9fe:a9fe"; "::ffff:a9fe:a9fe"; "::ffff:0:a9fe:a9fe"; "64:ff9b::a9fe:a9fe"; "64:ff9b:1:a9fe:a9:fe00::";
      "64:ff9b:1:a9:fe:a9fe::"; "64:ff9b:1:0:a9:fea9:fe00:0"; "64:ff9b:1::a9fe:a9fe"; "2002:a9fe:a9fe::1" ];
  (* Alibaba Cloud 100.100.100.200 (inside CGNAT 100.64.0.0/10) and its embedded forms. *)
  admitted ["100.100.100.199"] ["100.64.0.0/10"];
  admitted ~expect:"100.100.100.201" ["::ffff:6464:64c9"] ["100.0.0.0/8"];
  List.iter (fun form -> metadata [form] ["100.64.0.0/10"]; metadata [form] ["100.100.100.200/31"])
    [ "100.100.100.200"; "::6464:64c8"; "::ffff:6464:64c8"; "::ffff:0:6464:64c8"; "64:ff9b::6464:64c8";
      "64:ff9b:1:6464:64:c800::"; "64:ff9b:1:64:64:64c8::"; "64:ff9b:1:0:64:6464:c800:0"; "64:ff9b:1::6464:64c8";
      "2002:6464:64c8::1" ];
  metadata ["10.0.0.1"; "::ffff:a9fe:a9fe"] ["10.0.0.0/8"; "169.254.0.0/16"];
  (* Outside every declared range is still reported as such. *)
  (match admit ["10.0.0.1"] ["169.254.0.0/16"] with
   | Error A.Outside_declared_range -> ()
   | _ -> Alcotest.fail "outside declared range")

(* I-A: an IPv4-embedded answer for an internal endpoint is checked by its
   embedded IPv4 address against the declared IPv4 ranges, and the address
   returned for dialling is that 4-byte IPv4 address. *)
let internal_embedded () =
  let admitted_as expect texts ranges = match admit texts ranges with
    | Ok first ->
        Alcotest.(check string) (String.concat "," texts) (A.to_text (raw expect)) (A.to_text first);
        Alcotest.(check int) "dialled length" (String.length (raw expect)) (String.length first)
    | Error c -> Alcotest.failf "%s refused as %s" (String.concat "," texts) (A.category_label c) in
  let outside texts ranges = match admit texts ranges with
    | Error A.Outside_declared_range -> ()
    | Error c -> Alcotest.failf "%s refused as %s" (String.concat "," texts) (A.category_label c)
    | Ok _ -> Alcotest.failf "%s admitted" (String.concat "," texts) in
  (* 10.0.0.1 = a00:1. Local-use NAT64 uses the RFC 6052 /48 layout: 64:ff9b:1:a00:0:100::. *)
  let forms = [ "10.0.0.1"; "::ffff:a00:1"; "::a00:1"; "::ffff:0:a00:1"; "64:ff9b::a00:1";
                "64:ff9b:1:a00:0:100::"; "2002:a00:1::1"; "2002:a00:1:ffff::1" ] in
  List.iter (fun form -> admitted_as "10.0.0.1" [form] ["10.0.0.0/8"];
                         admitted_as "10.0.0.1" [form] ["10.0.0.0/16"];
                         admitted_as "10.0.0.1" [form] ["10.0.0.1/32"];
                         outside [form] ["10.1.0.0/16"];
                         outside [form] ["fd12::/32"]) forms;
  outside ["::ffff:b00:1"] ["10.0.0.0/8"];
  outside ["::ffff:a01:1"] ["10.0.0.0/16"];
  (* :: and ::1 are IPv6 unspecified and loopback, not IPv4-compatible addresses. *)
  outside ["::1"] ["0.0.0.0/8"];
  outside ["::"] ["0.0.0.0/8"];
  outside ["::1"] ["127.0.0.0/8"];
  (* Every address of the answer is checked; the first is the one dialled. *)
  admitted_as "10.0.0.1" ["::ffff:a00:1"; "10.0.0.2"] ["10.0.0.0/8"];
  admitted_as "10.0.0.2" ["10.0.0.2"; "64:ff9b::a00:1"] ["10.0.0.0/8"];
  outside ["10.0.0.2"; "::ffff:b00:1"] ["10.0.0.0/8"];
  (* Addresses that embed no IPv4 are unchanged. *)
  admitted_as "fd12::1" ["fd12::1"] ["fd12::/32"];
  admitted_as "64:ff9b:0:1::a00:1" ["64:ff9b:0:1::a00:1"] ["64:ff9b:0:1::/64"];
  outside ["64:ff9b:0:1::a00:1"] ["10.0.0.0/8"]

(* Fix round 4. The ranges come from a real declaration, so declaration and
   admission are checked together. *)
let declared texts =
  let limits = E.{ max_request_body = 65536; max_response_head = 8192; max_response_headers = 64;
                   max_response_body = 1048576 } in
  let timeouts = E.{ resolve_ms = 2000; connect_ms = 2000; handshake_ms = 3000; idle_ms = 2000; total_ms = 10000 } in
  let ranges = List.map (fun t -> match E.range t with Some r -> r | None -> Alcotest.failf "range %s" t) texts in
  match E.declare ~name:"local" ~endpoint_class:(E.Internal ranges) ~host:"localhost" ~port:8443 ~methods:[E.Get]
          ~path_prefix:"/" ~limits ~timeouts ~max_concurrent:1 () with
  | Ok t -> E.endpoint_class t
  | Error _ -> Alcotest.failf "declaration of %s refused" (String.concat "," texts)

(* I-1 option (a): with 127.0.0.0/8 and ::1/128 declared, the dual-stack
   "localhost" answer is admitted; ::1 is dialled as 16-byte IPv6 ::1, never
   unwrapped to IPv4. Without ::1/128 the same answer is refused whole. *)
let internal_ipv6_loopback () =
  let both = declared ["127.0.0.0/8"; "::1/128"] in
  let admitted_as expect cls texts = match A.admit cls (List.map raw texts) with
    | Ok first ->
        Alcotest.(check string) (String.concat "," texts) (A.to_text (raw expect)) (A.to_text first);
        Alcotest.(check int) "dialled length" (String.length (raw expect)) (String.length first)
    | Error c -> Alcotest.failf "%s refused as %s" (String.concat "," texts) (A.category_label c) in
  let refused_as expect cls texts = match A.admit cls (List.map raw texts) with
    | Error c -> Alcotest.(check string) (String.concat "," texts) (A.category_label expect) (A.category_label c)
    | Ok _ -> Alcotest.failf "%s admitted" (String.concat "," texts) in
  admitted_as "127.0.0.1" both ["127.0.0.1"; "::1"];
  admitted_as "::1" both ["::1"; "127.0.0.1"];
  admitted_as "::1" both ["::1"];
  admitted_as "::1" (declared ["::1/128"]) ["::1"];
  admitted_as "127.0.0.1" both ["::ffff:7f00:1"; "::1"];
  refused_as A.Outside_declared_range (declared ["127.0.0.0/8"]) ["127.0.0.1"; "::1"];
  refused_as A.Outside_declared_range (declared ["127.0.0.0/8"]) ["::1"; "127.0.0.1"];
  refused_as A.Outside_declared_range (declared ["::1/128"]) ["127.0.0.1"; "::1"];
  refused_as A.Outside_declared_range (declared ["::1/128"]) ["::ffff:7f00:1"];
  refused_as A.Outside_declared_range both ["::"];
  refused_as A.Outside_declared_range both ["::1"; "fd12::1"];
  refused_as A.Unspecified both ["::1"; "::2"];
  refused_as A.Outside_declared_range both ["::1"; "10.0.0.1"];
  (* Metadata is unchanged: refused inside any declaration. *)
  refused_as A.Metadata (declared ["127.0.0.0/8"; "::1/128"; "169.254.0.0/16"]) ["::1"; "169.254.169.254"];
  refused_as A.Metadata (declared ["127.0.0.0/8"; "::1/128"; "169.254.0.0/16"]) ["::1"; "::ffff:a9fe:a9fe"]

(* An internal answer whose IPv4 address, plain or unwrapped, is in 0.0.0.0/8 is
   refused whatever ranges are given (dialling it reaches the local host). The
   ranges here bypass declaration, which refuses 0.0.0.0/8 itself. 64:ff9b:1::a00:1
   is 10.0.0.1 in the local-use /96 layout; it is read in the /48 layout, which
   gives 0.0.0.0. *)
let internal_this_network () =
  let forms = [ "0.0.0.0"; "0.0.0.1"; "0.1.2.3"; "0.255.255.255"; "::ffff:0:1"; "::2"; "::a:1"; "::ffff:0:0:1";
                "64:ff9b::1"; "64:ff9b:1::a00:1"; "64:ff9b:1::"; "2002::1"; "2002:1:203::1" ] in
  let unspecified texts ranges = match admit texts ranges with
    | Error A.Unspecified -> ()
    | Error c -> Alcotest.failf "%s refused as %s" (String.concat "," texts) (A.category_label c)
    | Ok _ -> Alcotest.failf "%s admitted" (String.concat "," texts) in
  List.iter (fun form ->
    unspecified [form] ["0.0.0.0/8"];
    (* One refused address refuses the whole answer, in either position. *)
    List.iter (fun ranges -> unspecified [form] ranges; unspecified ["10.0.0.1"; form] ranges;
                             unspecified [form; "10.0.0.1"] ranges)
      [ ["0.0.0.0/8"; "10.0.0.0/8"]; ["10.0.0.0/8"]; ["0.0.0.0/32"; "0.0.0.1/32"; "10.0.0.0/8"] ])
    forms;
  (* Neighbours of 0.0.0.0/8 are unaffected. *)
  (match admit ["1.0.0.1"] ["1.0.0.0/8"] with
   | Ok first -> Alcotest.(check string) "1.0.0.1" "1.0.0.1" (A.to_text first)
   | Error c -> Alcotest.failf "1.0.0.1 refused as %s" (A.category_label c));
  (match A.admit (declared ["1.0.0.0/8"]) [raw "::ffff:100:1"] with
   | Ok first -> Alcotest.(check string) "::ffff:1.0.0.1" "1.0.0.1" (A.to_text first)
   | Error c -> Alcotest.failf "::ffff:100:1 refused as %s" (A.category_label c))

(* E7: [to_text] is the one canonical address text, the inet_ntop form the
   helper requires (RFC 5952, lower case, the leftmost longest zero run of two
   or more groups compressed, ::ffff:a.b.c.d and ::a.b.c.d mixed notation). The
   shared vectors are checked against the platform inet_ntop by test_helper.py. *)
let canonical_text () =
  let lines = In_channel.with_open_text "address_text_vectors.txt" In_channel.input_all
              |> String.split_on_char '\n' |> List.filter (fun l -> l <> "" && l.[0] <> '#') in
  Alcotest.(check bool) "vectors present" true (List.length lines > 40);
  List.iter (fun line ->
    match String.split_on_char ' ' line with
    | [hexed; text] ->
        let bytes = String.init (String.length hexed / 2)
            (fun i -> Char.chr (int_of_string ("0x" ^ String.sub hexed (2 * i) 2))) in
        Alcotest.(check string) hexed text (A.to_text bytes)
    | _ -> Alcotest.failf "bad vector line %S" line) lines

let () = Alcotest.run "outbound-address"
  [ "classify", [ Alcotest.test_case "categories" `Quick classification;
                  Alcotest.test_case "malformed raw" `Quick malformed_raw;
                  Alcotest.test_case "mixed answers" `Quick mixed_answers;
                  Alcotest.test_case "internal ranges" `Quick internal_ranges;
                  Alcotest.test_case "internal metadata" `Quick internal_metadata;
                  Alcotest.test_case "internal IPv4-embedded answers" `Quick internal_embedded;
                  Alcotest.test_case "internal IPv6 loopback (I-1)" `Quick internal_ipv6_loopback;
                  Alcotest.test_case "internal 0.0.0.0/8 refused" `Quick internal_this_network;
                  Alcotest.test_case "canonical text (E7)" `Quick canonical_text ] ]
