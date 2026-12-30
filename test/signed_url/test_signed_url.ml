module S = Framework_signed_url
module I = Framework_signed_url_internal
module C = Framework_crypto
module H = Framework_http.Http
module P = C.Purpose (struct let name = "notes.read_link" end) ()

let ok = Result.get_ok
let url path = ok (Framework_core.Safe_url.of_string path)
let deny = function Error S.Refused -> () | _ -> Alcotest.fail "expected signed URL refusal"

let signed () = Eio_main.run @@ fun env ->
  let runtime f = ok (Framework_crypto_bootstrap.with_runtime ~domain_mgr:(Eio.Stdenv.domain_mgr env)
                       (fun runtime -> f runtime; Ok ())) in
  runtime @@ fun runtime ->
  let key_id value = ok (C.Key_id.make value) in
  let private_key,public_key = ok (C.Signing.generate runtime P.value ~id:(key_id "key-one")) in
  let _,new_key = ok (C.Signing.generate runtime P.value ~id:(key_id "key-two")) in
  let now = ref 10000L in
  let clock () = !now in
  let origin = ok (S.loopback_origin ~port:8080) in
  let issuer = ok (S.issuer ~runtime ~purpose:P.value ~audience:"notes.app" ~origin ~clock private_key) in
  let verifier keys = ok (S.verifier ~runtime ~purpose:P.value ~audience:"notes.app" ~origin ~clock keys) in
  deny (S.verifier ~runtime ~purpose:P.value ~audience:"notes.app" ~origin ~clock []);
  deny (S.verifier ~runtime ~purpose:P.value ~audience:"notes.app" ~origin ~clock [public_key;public_key]);
  let verifier = verifier [public_key;new_key] in
  let endpoint = ok (S.numeric_get ~purpose:P.value ~name:"notes.show" ~prefix:(url "/notes") ~parameter:"id") in
  let id = Option.get (H.Numeric_id.of_int64 7L) in
  let signed = ok (S.issue issuer endpoint ~expires_in:60 id) in
  Alcotest.(check bool) "signed link includes path and canonical envelope" true
    (String.starts_with ~prefix:"/notes/7?v=1&kid=key-one&iat=10000&exp=10060&sig="
      (Framework_core.Safe_url.to_string signed));
  deny (S.issue issuer endpoint ~expires_in:0 id);
  deny (S.issue issuer endpoint ~expires_in:901 id);
  now := 9999L;
  deny (S.issue issuer endpoint ~expires_in:60 id);
  now := 253402300799L;
  deny (S.issue issuer endpoint ~expires_in:1 id);
  let registry = ok (H.create [S.route verifier endpoint (fun id -> H.text (Int64.to_string (H.Numeric_id.to_int64 id)))]) in
  Alcotest.(check bool) "signed endpoints expose no unsigned numeric URL" true
    (H.url_for_numeric_get registry ~name:"notes.show" id = None);
  let rows = H.routes registry in
  Alcotest.(check bool) "discover signed policy and typed parameter" true (List.exists
    (fun (row : H.manifest_entry) -> row.name = "notes.show" && row.path = "/notes/{id}" &&
      row.access = H.Protected "signed_url" && row.path_parameter = Some "id") rows)

let frozen_v1_payload () =
  (* Pins the v1 signed message for a fixed authority; the facade must keep it. *)
  let expected = String.concat "\n" ["framework.signed_url.v1"; "fixture.notes";
    "http://127.0.0.1:8080"; "GET"; "notes.index"; "/index"; "key-old"; "10000"; "10060"] in
  Alcotest.(check string) "v1 payload" expected
    (I.Testing.payload_v1 ~audience:"fixture.notes" ~origin:"http://127.0.0.1:8080"
       ~name:"notes.index" ~path:"/index" ~key_id:"key-old" ~issued:10000L ~expires:10060L)

let canonical_jti () =
  let check label expected value =
    Alcotest.(check bool) label expected (I.Testing.canonical_jti value) in
  check "canonical zero tail" true (String.make 43 'A');
  check "canonical mixed alphabet" true ("abcXYZ019-_" ^ String.make 31 'Q' ^ "w");
  List.iter (fun last -> check ("canonical final " ^ String.make 1 last) true (String.make 42 'z' ^ String.make 1 last))
    ['A';'E';'I';'M';'Q';'U';'Y';'c';'g';'k';'o';'s';'w';'0';'4';'8'];
  check "empty" false "";
  check "too short" false (String.make 42 'A');
  check "too long" false (String.make 44 'A');
  check "padded" false (String.make 42 'A' ^ "=");
  check "standard alphabet plus" false ("+" ^ String.make 42 'A');
  check "standard alphabet slash" false (String.make 21 'A' ^ "/" ^ String.make 21 'A');
  check "percent escape" false ("%41" ^ String.make 40 'A');
  check "non-ascii" false ("\xc3" ^ String.make 42 'A');
  List.iter (fun last -> check ("non-canonical final " ^ String.make 1 last) false (String.make 42 'A' ^ String.make 1 last))
    ['B';'D';'P';'Z';'b';'x';'z';'1';'9';'-';'_']

let with_runtime f = Eio_main.run @@ fun env ->
  ok (Framework_crypto_bootstrap.with_runtime ~domain_mgr:(Eio.Stdenv.domain_mgr env)
        (fun runtime -> f runtime; Ok ()))

let v2_shape () = with_runtime @@ fun runtime ->
  let private_key,_ = ok (C.Signing.generate runtime P.value ~id:(ok (C.Key_id.make "key-old"))) in
  let origin = ok (S.loopback_origin ~port:8080) in
  let issuer = ok (S.issuer ~runtime ~purpose:P.value ~audience:"fixture.notes" ~origin
    ~clock:(fun () -> 10000L) private_key) in
  let once = ok (S.once_get ~purpose:P.value ~name:"notes.once" ~path:(url "/once")) in
  let link = Framework_core.Safe_url.to_string (ok (S.issue_once issuer once ~expires_in:60 ())) in
  let base64url length value = String.length value = length &&
    String.for_all (function 'A'..'Z' | 'a'..'z' | '0'..'9' | '-' | '_' -> true | _ -> false) value in
  let shape = match String.split_on_char '?' link with
    | ["/once"; query] -> (match String.split_on_char '&' query with
        | ["v=2"; "kid=key-old"; jti; "iat=10000"; "exp=10060"; signature] ->
            String.starts_with ~prefix:"jti=" jti && base64url 43 (String.sub jti 4 (String.length jti - 4)) &&
            String.starts_with ~prefix:"sig=" signature &&
            base64url 4412 (String.sub signature 4 (String.length signature - 4))
        | _ -> false)
    | _ -> false in
  Alcotest.(check bool) "v2 link shape" true shape;
  let second = Framework_core.Safe_url.to_string (ok (S.issue_once issuer once ~expires_in:60 ())) in
  Alcotest.(check bool) "fresh jti per issue" true (link <> second);
  deny (S.issue_once issuer once ~expires_in:0 ());
  deny (S.issue_once issuer once ~expires_in:901 ());
  let numeric = ok (S.once_numeric_get ~purpose:P.value ~name:"notes.once_show" ~prefix:(url "/once-notes") ~parameter:"id") in
  let id = Option.get (H.Numeric_id.of_int64 7L) in
  Alcotest.(check bool) "v2 numeric link carries the typed parameter" true
    (String.starts_with ~prefix:"/once-notes/7?v=2&kid=key-old&jti="
      (Framework_core.Safe_url.to_string (ok (S.issue_once issuer numeric ~expires_in:60 id))));
  let slug = ok (S.once_slug_get ~purpose:P.value ~name:"notes.once_slug" ~prefix:(url "/once-reports") ~parameter:"slug") in
  let report = Option.get (H.Slug.of_string "yearly-review") in
  Alcotest.(check bool) "v2 slug link carries the typed parameter" true
    (String.starts_with ~prefix:"/once-reports/yearly-review?v=2&kid=key-old&jti="
      (Framework_core.Safe_url.to_string (ok (S.issue_once issuer slug ~expires_in:60 report))))

let once_discovery () = with_runtime @@ fun runtime ->
  let _,public_key = ok (C.Signing.generate runtime P.value ~id:(ok (C.Key_id.make "key-one"))) in
  let origin = ok (S.loopback_origin ~port:8080) in
  let verifier = ok (S.verifier ~runtime ~purpose:P.value ~audience:"notes.app" ~origin
    ~clock:(fun () -> 10000L) [public_key]) in
  let once = ok (S.once_get ~purpose:P.value ~name:"notes.once" ~path:(url "/once")) in
  Alcotest.(check string) "verifier purpose name" "notes.read_link" (I.verifier_purpose_name verifier);
  let registry = ok (H.create [I.route_once_with verifier once ~consume:(fun _ -> Ok ())
    (fun () -> H.text "once")]) in
  Alcotest.(check bool) "single-use routes expose no unsigned URL" true
    (H.url_for_get registry ~name:"notes.once" = None);
  Alcotest.(check bool) "discover single-use signed policy" true (List.exists
    (fun (row : H.manifest_entry) -> row.name = "notes.once" && row.path = "/once" &&
      row.access = H.Protected "signed_url_once") (H.routes registry))

let () = Alcotest.run "signed links" ["reviewed signing", [
  Alcotest.test_case "capacity, discovery and unsigned link refusal" `Quick signed;
  Alcotest.test_case "frozen v1 payload" `Quick frozen_v1_payload;
  Alcotest.test_case "canonical single-use identifier" `Quick canonical_jti;
  Alcotest.test_case "v2 single-use link shape" `Quick v2_shape;
  Alcotest.test_case "single-use discovery and purpose name" `Quick once_discovery;
]]
