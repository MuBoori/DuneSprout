open Framework_crypto
module Bootstrap = Framework_crypto_bootstrap
module Session = Purpose (struct let name = "session" end) ()
module Reset = Purpose (struct let name = "reset" end) ()

let get = function Ok value -> value | Error error -> Alcotest.fail (Error.code error)
let expect_error expected = function
  | Error actual -> Alcotest.(check string) "fixed error" (Error.message expected) (Error.message actual)
  | Ok _ -> Alcotest.fail "expected crypto error"

let with_runtime f () = Eio_main.run @@ fun env ->
  let domain_mgr = Eio.Stdenv.domain_mgr env in
  get (Bootstrap.with_runtime ~domain_mgr (fun runtime -> f domain_mgr runtime; Ok ()))

let base64url bytes = Base64.encode_exn ~pad:false ~alphabet:Base64.uri_safe_alphabet bytes
let wire runtime token = get (Bootstrap.Provisioning.token_to_wire runtime token)
let zeros = String.make 43 'A'

let randomness = with_runtime @@ fun _ runtime ->
  let seen = Hashtbl.create 64 in
  for _ = 1 to 64 do
    let token = get (Token.create runtime Session.value) in
    let encoded = wire runtime token in
    let bytes = Base64.decode_exn ~pad:false ~alphabet:Base64.uri_safe_alphabet encoded in
    Alcotest.(check int) "bytes" 32 (String.length bytes);
    Alcotest.(check int) "wire characters" 43 (String.length encoded);
    Alcotest.(check bool) "distinct random tokens" false (Hashtbl.mem seen encoded);
    Hashtbl.add seen encoded ();
    let imported = get (Token.parse runtime Session.value encoded) in
    Alcotest.(check bool) "token imports losslessly" true (get (Token.matches runtime imported (get (Token.digest runtime token))))
  done

let canonical_wire = with_runtime @@ fun _ runtime ->
  let canonical = base64url (String.init 32 Char.chr) in
  Alcotest.(check string) "canonical wire" canonical
    (wire runtime (get (Token.parse runtime Session.value canonical)));
  List.iter (fun input -> expect_error Error.Invalid_input (Token.parse runtime Session.value input))
    [String.sub zeros 0 42; zeros ^ "A"; zeros ^ "=";
     String.sub zeros 0 42 ^ "B"; String.sub zeros 0 42 ^ "+"; " " ^ String.sub zeros 1 42;
     "secret-marker-which-must-never-appear-in-err"]

let bound_digest = with_runtime @@ fun _ runtime ->
  let session = get (Token.parse runtime Session.value zeros) in
  let reset = get (Token.parse runtime Reset.value zeros) in
  let session_digest = get (Token.digest runtime session) in
  let reset_digest = get (Token.digest runtime reset) in
  let session_wire = Token.digest_to_string session_digest in
  let reset_wire = Token.digest_to_string reset_digest in
  Alcotest.(check string) "SHA-256 of prefix, length, purpose and zero credential"
    "4_0Cw-B_N38gWTtzFDaGNNZ9pTmae_LVd1n7_Cz2_sY" session_wire;
  Alcotest.(check string) "different purpose changes digest"
    "ZKf_ON7980G0TI-gov5knocfcmH7KYPYRA4gbASNWX4" reset_wire;
  let stored = get (Token.digest_of_string Session.value session_wire) in
  Alcotest.(check bool) "canonical stored digest" true (get (Token.matches runtime session stored));
  let other_purpose = get (Token.digest_of_string Session.value reset_wire) in
  Alcotest.(check bool) "deliberately imported mismatched digest" false (get (Token.matches runtime session other_purpose));
  List.iter (fun input -> expect_error Error.Invalid_input (Token.digest_of_string Session.value input))
    [""; session_wire ^ "="; String.sub zeros 0 42 ^ "B"; String.make 43 '!']

let ownership () = Eio_main.run @@ fun env ->
  let domain_mgr = Eio.Stdenv.domain_mgr env in
  let token, digest, expired = get (Bootstrap.with_runtime ~domain_mgr (fun first ->
    let token = get (Token.create first Session.value) in
    let digest = get (Token.digest first token) in
    get (Bootstrap.with_runtime ~domain_mgr (fun second ->
      expect_error Error.Closed (Token.digest second token);
      expect_error Error.Closed (Token.matches second token digest);
      expect_error Error.Closed (Bootstrap.Provisioning.token_to_wire second token);
      Ok ()));
    Ok (token, digest, first))) in
  expect_error Error.Closed (Token.create expired Session.value);
  expect_error Error.Closed (Token.parse expired Session.value zeros);
  expect_error Error.Closed (Token.digest expired token);
  expect_error Error.Closed (Bootstrap.Provisioning.token_to_wire expired token);
  get (Bootstrap.with_runtime ~domain_mgr (fun live ->
    expect_error Error.Closed (Token.matches live token digest);
    let bytes = String.make 43 'A' in
    let old_wire = get (Bootstrap.with_runtime ~domain_mgr (fun owner ->
      let token = get (Token.parse owner Session.value bytes) in
      Ok (Token.digest_to_string (get (Token.digest owner token))))) in
    let recovered = get (Token.digest_of_string Session.value old_wire) in
    let imported = get (Token.parse live Session.value bytes) in
    Alcotest.(check bool) "stored digest survives close" true (get (Token.matches live imported recovered));
    Ok ()))

let metadata () =
  let valid = ["abc"; "1_a-9"; String.make 32 'a'] in
  List.iter (fun id -> Alcotest.(check string) "valid key ID" id (Key_id.to_string (get (Key_id.make id)))) valid;
  List.iter (fun id -> expect_error Error.Invalid_input (Key_id.make id))
    [""; "Upper"; "."; "a b"; "secret\000"; String.make 33 'a'];
  List.iter (fun name ->
    let rejected = try
      let module Invalid = Purpose (struct let name = name end) () in
      ignore Invalid.value;
      false
    with Invalid_argument _ -> true in
    Alcotest.(check bool) "invalid purpose rejected at module initialization" true rejected)
    [""; ".test"; "9test"; "Upper"; "has space"; "test\000"; String.make 65 'a']

let () = Alcotest.run "Crypto token" ["token contract", [
  Alcotest.test_case "fixed-size native randomness" `Quick randomness;
  Alcotest.test_case "strict canonical wire" `Quick canonical_wire;
  Alcotest.test_case "purpose-bound known answers" `Quick bound_digest;
  Alcotest.test_case "ownership, close, and stored portability" `Quick ownership;
  Alcotest.test_case "metadata validation" `Quick metadata;
]]
