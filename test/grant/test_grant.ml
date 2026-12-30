(* Pure grant codec, verification and purpose-separation cases. Every case
   runs and is reported, so a red run names each failing case. Keys are
   generated per run, except the frozen v1 vector's documented NON-SECRET
   PUBLIC TEST seed (bytes 0x20..0x3f, key ID grant-v1-vector), which must
   never be used outside tests.

   Modes: no argument runs the cases against grant_v1_vector.txt in the
   current directory; [print-vector] prints a fresh vector file;
   [verify PUBLIC_KEY_FILE GRANT_FILE [unattended]] decodes and verifies one
   grant file with the framework-operator-1 public key (unpadded base64url
   text) and prints [ok CLASS USES ARGC] or [error CODE]. *)
module G = Framework_grant
module I = Framework_grant_issuer
module A = Framework_audit
module C = Framework_crypto
module K = Framework_crypto_bootstrap

let failures = ref []
let case name f =
  match f () with
  | () -> Printf.printf "PASS %s\n%!" name
  | exception (Eio.Cancel.Cancelled _ as e) -> raise e
  | exception e ->
      failures := name :: !failures;
      Printf.printf "FAIL %s: %s\n%!" name (Printexc.to_string e)

let get = function Some v -> v | None -> failwith "expected a value"
let ok = function Ok v -> v | Error e -> failwith (C.Error.code e)
let fine = function Ok v -> v | Error e -> failwith ("grant error " ^ G.error_code e)
let key_id s = ok (C.Key_id.make s)
let refused expected = function
  | Ok _ -> failwith "accepted"
  | Error e when e = expected -> ()
  | Error e -> failwith ("refused as " ^ G.error_code e ^ ", expected " ^ G.error_code expected)
let rejected = function Ok _ -> failwith "accepted" | Error (_ : G.error) -> ()

let b64 text = match Base64.decode ~pad:false ~alphabet:Base64.uri_safe_alphabet text with
  | Ok v -> v | Error _ -> failwith "base64"
let lines text = String.split_on_char '\n' text
let join = String.concat "\n"
let replace_line text index f = lines text |> List.mapi (fun i l -> if i = index then f l else l) |> join

let fifteen_minutes = 900_000L
let day = 86_400_000L
let start = 1765000000000L
let nonce = "00112233445566778899aabbccddeeff"
let installation = "0123456789abcdef0123456789abcdef"

let make ?(unattended = false) ?(issuer = G.key_id_text) ?(grant = nonce) ?(application = "framework-demo")
    ?(version = "0.1.0~dev") ?(operation = "notes:delete") ?(grant_class = G.Write)
    ?(installation = Some installation) ?(not_before_ms = start) ?lifetime ?(uses = 1)
    ?(arguments = ["5"; "--force"; "--json"]) () =
  let lifetime = Option.value lifetime ~default:fifteen_minutes in
  G.unsigned ~unattended ~issuer:(key_id issuer) ~grant ~application:(get (A.application application))
    ~version:(get (A.version version)) ~operation:(get (A.operation operation)) ~grant_class ~installation
    ~not_before_ms ~expires_ms:(Int64.add not_before_ms lifetime) ~uses ~arguments

let fake_signature = String.make 3309 '\x5a'
let fake u = fine (G.signed u fake_signature)
let file () = G.encode (fake (fine (make ())))

let with_runtime f =
  Eio_main.run @@ fun env ->
  ok (K.with_runtime ~domain_mgr:(Eio.Stdenv.domain_mgr env) ~workers:1 (fun runtime -> Ok (f runtime)))

(* A fresh seed per run, imported under any purpose and key ID. *)
let fresh_seed runtime =
  let private_key, public_key = ok (C.Signing.generate runtime G.purpose ~id:(key_id "grant-test")) in
  let _, seed = ok (K.Provisioning.signing_private_key_to_seed runtime private_key) in
  C.Signing.destroy_private_key private_key; C.Signing.destroy_public_key public_key;
  seed

let import runtime purpose ~id seed =
  ok (K.Provisioning.signing_private_key_of_seed runtime purpose ~id:(key_id id) (Bytes.copy seed))

let codec () =
  case "a write grant round-trips byte-exactly" (fun () ->
    let u = fine (make ()) in
    let t = fake u in
    let bytes = G.encode t in
    assert (G.decode ~unattended:false bytes = Ok t);
    assert (G.encode (fine (G.decode ~unattended:false bytes)) = bytes);
    assert (List.length (lines bytes) = 1 + 12 + 3 + 1);
    assert (String.starts_with ~prefix:(G.text u ^ "\nsignature=") bytes);
    assert (not (String.ends_with ~suffix:"\n" bytes)));
  case "the unsigned text has the fixed field order" (fun () ->
    let expected = join [
      "framework.grant.v1"; "issuer=framework-operator-1"; "grant=" ^ nonce; "application=framework-demo";
      "version=0.1.0~dev"; "operation=notes:delete"; "class=write"; "environment=production";
      "installation=" ^ installation; "not_before_ms=1765000000000"; "expires_ms=1765000900000";
      "uses=1"; "argc=3"; "arg=5"; "arg=--force"; "arg=--json"] in
    assert (G.text (fine (make ())) = expected));
  case "read, migration, external, bootstrap and unattended grants round-trip" (fun () ->
    List.iter (fun (unattended, u) ->
      let t = fake (fine u) in
      assert (G.decode ~unattended (G.encode t) = Ok t)) [
      false, make ~grant_class:G.Read ~operation:"notes:list" ~uses:1024 ~lifetime:day ~arguments:[] ();
      false, make ~grant_class:G.Migration ~operation:"migrate" ~arguments:["--force"] ();
      false, make ~grant_class:G.External ~operation:"mail:send" ();
      false, make ~grant_class:G.Migration ~operation:"audit:install" ~installation:None ~arguments:["--force"] ();
      true, make ~unattended:true ~grant_class:G.Write ~operation:"schedule:run" ~uses:1440 ~lifetime:day
        ~arguments:["--force"] ()]);
  case "arguments are percent-encoded canonically" (fun () ->
    let u = fine (make ~arguments:["a b"; "100%"; ""; "x\ny"; "\xc3\xa9"; "A-z0.9_:/=+@-"; "\r"; "*"] ()) in
    let args = lines (G.text u) |> List.filter (String.starts_with ~prefix:"arg=") in
    assert (args = ["arg=a%20b"; "arg=100%25"; "arg="; "arg=x%0Ay"; "arg=%C3%A9"; "arg=A-z0.9_:/=+@-";
                    "arg=%0D"; "arg=%2A"]);
    let t = fake u in
    assert (G.decode ~unattended:false (G.encode t) = Ok t));
  let m () = file () in
  case "extra fields are refused" (fun () ->
    List.iter (fun bytes -> refused G.Malformed (G.decode ~unattended:false bytes)) [
      m () ^ "\nextra=1"; m () ^ "\n"; "\n" ^ m ();
      replace_line (m ()) 12 (fun l -> l ^ "\nnote=1");
      replace_line (m ()) 13 (fun l -> l ^ "\narg=6")]);
  case "missing fields are refused" (fun () ->
    List.iteri (fun i _ ->
      let without = lines (m ()) |> List.filteri (fun j _ -> j <> i) |> join in
      rejected (G.decode ~unattended:false without)) (lines (m ())));
  case "reordered fields are refused" (fun () ->
    (* Swapping two argument lines is another argv, which the signature
       covers; every other adjacent swap is malformed. *)
    let l = Array.of_list (lines (m ())) in
    List.iter (fun i ->
      let s = Array.copy l in
      let t = s.(i) in s.(i) <- s.(i + 1); s.(i + 1) <- t;
      refused G.Malformed (G.decode ~unattended:false (join (Array.to_list s))))
      (List.init 13 Fun.id @ [Array.length l - 2]));
  case "duplicate fields are refused" (fun () ->
    List.iteri (fun i _ ->
      let doubled = lines (m ()) |> List.mapi (fun j l -> if j = i then l ^ "\n" ^ l else l) |> join in
      rejected (G.decode ~unattended:false doubled)) (lines (m ())));
  case "non-canonical decimals are refused" (fun () ->
    List.iter (fun (index, value) ->
      refused G.Malformed (G.decode ~unattended:false (replace_line (m ()) index (fun _ -> value)))) [
      9, "not_before_ms=01765000000000"; 9, "not_before_ms=+1765000000000"; 9, "not_before_ms= 1765000000000";
      9, "not_before_ms=-1"; 9, "not_before_ms=1.7e12"; 9, "not_before_ms=253402300800000";
      10, "expires_ms=0x19"; 10, "expires_ms=1765000900000 "; 10, "expires_ms=";
      11, "uses=01"; 11, "uses=1441"; 11, "uses=+1"; 12, "argc=03"; 12, "argc=+3"]);
  case "non-canonical percent-encoding is refused" (fun () ->
    List.iter (fun value ->
      refused G.Malformed (G.decode ~unattended:false (replace_line (m ()) 13 (fun _ -> "arg=" ^ value)))) [
      "%2a"; "%41"; "%35"; "a b"; "%"; "%2"; "%G0"; "a%2"; "*"; "%2D"; "\xc3\xa9"; "%00"]);
  case "CR and NUL are refused" (fun () ->
    List.iter (fun bytes -> refused G.Malformed (G.decode ~unattended:false bytes)) [
      replace_line (m ()) 3 (fun l -> l ^ "\r"); String.concat "\r\n" (lines (m ()));
      replace_line (m ()) 13 (fun _ -> "arg=5\000"); m () ^ "\000"; "\000" ^ m ()];
    rejected (make ~arguments:["a\000b"] ()));
  case "over-length and too many arguments are refused" (fun () ->
    ignore (fine (make ~arguments:[String.make 1024 'a'] ()));
    rejected (make ~arguments:[String.make 1025 'a'] ());
    ignore (fine (make ~arguments:(List.init 32 string_of_int) ()));
    rejected (make ~arguments:(List.init 33 string_of_int) ());
    let long = replace_line (m ()) 13 (fun _ -> "arg=" ^ String.make 1025 'a') in
    refused G.Malformed (G.decode ~unattended:false long));
  case "argc mismatches are refused" (fun () ->
    List.iter (fun value ->
      refused G.Malformed (G.decode ~unattended:false (replace_line (m ()) 12 (fun _ -> value))))
      ["argc=2"; "argc=4"; "argc=0"; "argc=33"]);
  case "files over 16 KiB are refused" (fun () ->
    (* 32 arguments of 1024 encoded bytes: valid fields, too large a file. *)
    let arguments = List.init 32 (fun _ -> String.make 1024 'a') in
    refused G.Malformed (make ~arguments ());
    let text = join (List.filteri (fun i _ -> i < 12) (lines (m ())) @
                     ["argc=32"] @ List.map (fun a -> "arg=" ^ a) arguments @
                     ["signature=" ^ Base64.encode_string ~pad:false ~alphabet:Base64.uri_safe_alphabet fake_signature]) in
    assert (String.length text > G.max_bytes);
    refused G.Malformed (G.decode ~unattended:false text);
    refused G.Malformed (G.decode ~unattended:false (String.make (G.max_bytes + 1) 'a')));
  case "uses and lifetime outside the class bounds are refused" (fun () ->
    List.iter (fun u -> refused G.Out_of_bounds u) [
      make ~uses:2 (); make ~lifetime:(Int64.succ fifteen_minutes) ();
      make ~grant_class:G.Migration ~operation:"migrate" ~uses:2 ();
      make ~grant_class:G.External ~operation:"mail:send" ~lifetime:(Int64.succ fifteen_minutes) ();
      make ~grant_class:G.Read ~uses:1025 (); make ~grant_class:G.Read ~lifetime:(Int64.succ day) ();
      make ~unattended:true ~uses:1441 ~lifetime:day (); make ~uses:0 ();
      make ~unattended:true ~uses:1440 ~lifetime:(Int64.succ day) ();
      make ~lifetime:0L (); make ~lifetime:(-1L) ()];
    ignore (fine (make ~lifetime:fifteen_minutes ()));
    ignore (fine (make ~grant_class:G.Read ~uses:1024 ~lifetime:day ()));
    ignore (fine (make ~unattended:true ~uses:1440 ~lifetime:day ()));
    assert (G.bounds ~unattended:false G.Write = (1, fifteen_minutes));
    assert (G.bounds ~unattended:false G.Migration = (1, fifteen_minutes));
    assert (G.bounds ~unattended:false G.External = (1, fifteen_minutes));
    assert (G.bounds ~unattended:false G.Read = (1024, day));
    assert (G.bounds ~unattended:true G.Write = (1440, day));
    (* The decoder applies the same bounds, and an unattended grant is not
       accepted for an attended operation. *)
    refused G.Out_of_bounds (G.decode ~unattended:false (replace_line (m ()) 11 (fun _ -> "uses=2")));
    refused G.Out_of_bounds (G.decode ~unattended:false (replace_line (m ()) 10 (fun _ -> "expires_ms=1765000900001")));
    refused G.Out_of_bounds (G.decode ~unattended:false (replace_line (m ()) 10 (fun _ -> "expires_ms=1765000000000")));
    refused G.Out_of_bounds (G.decode ~unattended:false (replace_line (m ()) 11 (fun _ -> "uses=0")));
    let unattended = G.encode (fake (fine (
      make ~unattended:true ~operation:"schedule:run" ~uses:1440 ~lifetime:day ()))) in
    ignore (fine (G.decode ~unattended:true unattended));
    refused G.Out_of_bounds (G.decode ~unattended:false unattended));
  case "a non-canonical grant outside the class bounds is malformed, not out of bounds" (fun () ->
    (* The canonical re-encode check runs before the class bounds, so bytes
       the encoder never produces report Malformed whatever their bounds. *)
    let over = replace_line (m ()) 11 (fun _ -> "uses=2") in
    refused G.Out_of_bounds (G.decode ~unattended:false over);
    List.iter (fun (index, value) ->
      try refused G.Malformed (G.decode ~unattended:false (replace_line over index (fun _ -> value)))
      with Failure reason -> failwith (Printf.sprintf "line %d %S: %s" index value reason)) [
      9, "not_before_ms=01765000000000"; 10, "expires_ms=+1765000900000"; 12, "argc=03";
      13, "arg=%2a"; 13, "arg=%35"; 1, "issuer=Framework-operator-1";
      16, "signature=" ^ Base64.encode_string ~pad:false fake_signature ^ "A"];
    refused G.Malformed (G.decode ~unattended:false (over ^ "\n"));
    refused G.Malformed (G.decode ~unattended:false (String.concat "\r\n" (lines over)));
    let installation_less = replace_line (m ()) 8 (fun _ -> "installation=-") in
    refused G.Out_of_bounds (G.decode ~unattended:false installation_less);
    refused G.Malformed (G.decode ~unattended:false (replace_line installation_less 13 (fun _ -> "arg=%2a"))));
  case "installation=- is accepted only for the audit:install migration grant" (fun () ->
    ignore (fine (make ~grant_class:G.Migration ~operation:"audit:install" ~installation:None ()));
    refused G.Out_of_bounds (make ~installation:None ());
    refused G.Out_of_bounds (make ~grant_class:G.Migration ~operation:"migrate" ~installation:None ());
    refused G.Out_of_bounds (make ~grant_class:G.Write ~operation:"audit:install" ~installation:None ());
    refused G.Out_of_bounds (G.decode ~unattended:false (replace_line (m ()) 8 (fun _ -> "installation=-"))));
  case "only the production environment is accepted" (fun () ->
    List.iter (fun value ->
      refused G.Malformed (G.decode ~unattended:false (replace_line (m ()) 7 (fun _ -> "environment=" ^ value))))
      ["development"; "test"; "staging"; "Production"; ""; "-"; "production "]);
  case "other renamed and non-canonical fields are refused" (fun () ->
    List.iter (fun (index, value) ->
      try refused G.Malformed (G.decode ~unattended:false (replace_line (m ()) index (fun _ -> value)))
      with Failure reason -> failwith (Printf.sprintf "line %d %S: %s" index value reason)) [
      0, "framework.grant.v2"; 0, "framework.audit.v1"; 1, "issuer=Framework-Operator-1"; 1, "issuer=";
      2, "grant=00112233445566778899AABBCCDDEEFF"; 2, "grant=00112233445566778899aabbccddeef";
      2, "Grant=" ^ nonce; 3, "application=Framework-demo"; 4, "version=-1"; 5, "operation=Notes:delete";
      6, "class=admin"; 6, "class=Write"; 6, "class=";
      8, "installation=0123456789ABCDEF0123456789ABCDEF"; 8, "installation="; 8, "installation=--";
      (* The standard alphabet, and padding (3309 bytes need none). *)
      16, "signature=" ^ Base64.encode_string ~pad:false (String.make 3309 '\xff');
      16, "signature=" ^ Base64.encode_string ~pad:false ~alphabet:Base64.uri_safe_alphabet fake_signature ^ "=";
      16, "signature=" ^ Base64.encode_string ~pad:true (String.make 3308 'a');
      16, "signature=" ^ Base64.encode_string ~pad:false fake_signature ^ "A";
      16, "signature=" ^ Base64.encode_string ~pad:false ~alphabet:Base64.uri_safe_alphabet (String.make 3308 'a');
      16, "signature="]);
  case "class labels are closed" (fun () ->
    List.iter (fun c -> assert (G.class_of_label (G.class_label c) = Some c)) [G.Read; G.Write; G.Migration; G.External];
    assert (List.map G.class_label [G.Read; G.Write; G.Migration; G.External] = ["read"; "write"; "migration"; "external"]);
    assert (G.class_of_label "Read" = None && G.class_of_label "admin" = None));
  case "fixed identities" (fun () ->
    assert (G.key_id_text = "framework-operator-1");
    assert (G.max_bytes = 16384);
    refused G.Malformed (G.signed (fine (make ())) (String.make 3308 'a')))

let verification () =
  with_runtime @@ fun runtime ->
  let seed = fresh_seed runtime in
  let private_key, public_key = import runtime G.purpose ~id:G.key_id_text seed in
  let sign u = ok (I.sign runtime private_key public_key (fine u)) in
  let t = sign (make ()) in
  let bytes = G.encode t in
  let check ?(unattended = false) bytes = match G.decode ~unattended bytes with
    | Error _ as e -> e
    | Ok t -> G.verify runtime public_key t in
  case "a valid grant verifies" (fun () ->
    fine (check bytes);
    fine (check (G.encode (sign (make ~grant_class:G.Read ~uses:1024 ~lifetime:day ~arguments:[] ())))));
  case "a flipped byte anywhere is refused" (fun () ->
    for i = 0 to String.length bytes - 1 do
      let b = Bytes.of_string bytes in
      Bytes.set b i (Char.chr (Char.code (Bytes.get b i) lxor 1));
      match check (Bytes.to_string b) with
      | Ok () -> failwith (Printf.sprintf "flipped byte %d verified" i)
      | Error _ -> ()
    done);
  case "a changed field value with a valid encoding is a bad signature" (fun () ->
    List.iter (fun (index, value) ->
      refused G.Bad_signature (check (replace_line bytes index (fun _ -> value)))) [
      2, "grant=00112233445566778899aabbccddeefe"; 3, "application=framework-demp"; 4, "version=0.1.1~dev";
      5, "operation=notes:update"; 6, "class=migration"; 8, "installation=0123456789abcdef0123456789abcdee";
      9, "not_before_ms=1765000000001"; 10, "expires_ms=1765000899999"; 13, "arg=6"; 14, "arg=--forcE";
      15, "arg=--jsoN"]);
  case "a flipped signature byte is a bad signature" (fun () ->
    List.iter (fun i ->
      let s = Bytes.of_string t.G.signature in
      Bytes.set s i (Char.chr (Char.code (Bytes.get s i) lxor 0x80));
      refused G.Bad_signature (G.verify runtime public_key (fine (G.signed t.G.unsigned (Bytes.to_string s)))))
      [0; 1; 1654; 3307; 3308]);
  case "a grant signed under the audit purpose with the same seed is refused" (fun () ->
    let audit_private, audit_public = import runtime A.purpose ~id:G.key_id_text seed in
    let signature = ok (C.Signing.sign runtime A.purpose audit_private (G.text t.G.unsigned)) in
    let forged = fine (G.signed t.G.unsigned (C.Signing.signature_to_bytes signature)) in
    refused G.Bad_signature (G.verify runtime public_key forged);
    refused G.Bad_signature (check (G.encode forged));
    (* The same public key bytes under both purposes; only the purpose differs. *)
    assert (ok (C.Signing.public_key_to_bytes runtime audit_public) = ok (C.Signing.public_key_to_bytes runtime public_key));
    (* And a grant signature does not verify as an audit signature. *)
    let grant_signature = ok (C.Signing.signature_of_bytes A.purpose t.G.signature) in
    assert (ok (C.Signing.verify runtime A.purpose audit_public ~message:(G.text t.G.unsigned) grant_signature) = false));
  case "a grant signed with the audit seed is refused" (fun () ->
    let audit_seed = fresh_seed runtime in
    let other_private, other_public = import runtime G.purpose ~id:G.key_id_text audit_seed in
    let forged = ok (I.sign runtime other_private other_public (fine (make ()))) in
    refused G.Bad_signature (G.verify runtime public_key forged);
    (* The issuer refuses a private key that does not match the public key. *)
    (match I.sign runtime other_private public_key (fine (make ())) with
     | Error C.Error.Invalid_input -> ()
     | Ok _ -> failwith "mismatched pair signed"
     | Error e -> failwith (C.Error.code e)));
  case "a wrong key ID is refused" (fun () ->
    let other_private, other_public = import runtime G.purpose ~id:"framework-operator-2" seed in
    let other = ok (I.sign runtime other_private other_public (fine (make ~issuer:"framework-operator-2" ()))) in
    refused G.Wrong_key (G.verify runtime public_key other);
    let _, audit_named = import runtime G.purpose ~id:"framework-audit-1" seed in
    refused G.Wrong_key (G.verify runtime audit_named t);
    (* Signing a grant that names another issuer is refused. *)
    (match I.sign runtime private_key public_key (fine (make ~issuer:"framework-operator-2" ())) with
     | Error C.Error.Invalid_input -> ()
     | Ok _ -> failwith "signed under another issuer"
     | Error e -> failwith (C.Error.code e)));
  case "verification runs its hook once per signature check" (fun () ->
    let count = ref 0 in
    fine (G.verify ~before_verify:(fun () -> incr count) runtime public_key t);
    assert (!count = 1);
    let _ = G.verify ~before_verify:(fun () -> incr count) runtime public_key
        (fine (G.signed t.G.unsigned fake_signature)) in
    assert (!count = 2));
  case "the operator key pin is domain-separated from the audit pin" (fun () ->
    let pin = ok (G.key_pin runtime public_key) in
    let _, audit_public = import runtime A.purpose ~id:G.key_id_text seed in
    assert (String.length pin = 96 && String.for_all (function '0'..'9' | 'a'..'f' -> true | _ -> false) pin);
    assert (pin <> ok (A.key_pin runtime audit_public));
    let raw = ok (C.Signing.public_key_to_bytes runtime public_key) in
    assert (pin = Digestif.SHA384.(to_hex (digest_string ("framework.grant.v1.key\000" ^ raw)))));
  Bytes.fill seed 0 (Bytes.length seed) '\000'

(* {1 The frozen v1 vector} *)

let vector_seed = Bytes.init 32 (fun i -> Char.chr (0x20 + i))
let vector_grants () = [
  make ~issuer:"grant-v1-vector" ();
  make ~issuer:"grant-v1-vector" ~grant:"ffeeddccbbaa99887766554433221100" ~operation:"notes:find"
    ~grant_class:G.Read ~uses:1024 ~lifetime:day ~arguments:["7"; "--json"; "x y%/\xc3\xa9"; ""] ();
  make ~issuer:"grant-v1-vector" ~grant:"0f0e0d0c0b0a09080706050403020100" ~operation:"audit:install"
    ~grant_class:G.Migration ~installation:None ~arguments:["--force"; "--json"] ();
  make ~unattended:true ~issuer:"grant-v1-vector" ~grant:"a0a1a2a3a4a5a6a7a8a9aaabacadaeaf"
    ~operation:"schedule:run" ~uses:1440 ~lifetime:day ~arguments:["--force"] ()]
let vector_unattended = [false; false; false; true]

let header public_raw = String.concat "\n" [
  "# Frozen framework.grant.v1 vectors. NON-SECRET PUBLIC TEST VECTOR: the seed is the";
  "# documented test bytes 0x20..0x3f with key ID grant-v1-vector; never use it outside tests.";
  "# ML-DSA-65 signing is randomized: these committed grants must keep decoding, re-encoding";
  "# byte-identically and verifying. Each grant follows a line holding only %%.";
  "public_key_sha256=" ^ Digestif.SHA256.(to_hex (digest_string public_raw))]

let print_vector () =
  with_runtime @@ fun runtime ->
  let private_key, public_key = import runtime G.purpose ~id:"grant-v1-vector" vector_seed in
  let public_raw = ok (C.Signing.public_key_to_bytes runtime public_key) in
  print_string (header public_raw);
  List.iter (fun u -> print_string ("\n%%\n" ^ G.encode (ok (I.sign runtime private_key public_key (fine u)))))
    (vector_grants ());
  print_string "\n"

(* The header, then each grant after a line holding only %%. *)
let split text =
  let marker = "\n%%\n" and n = String.length text in
  let m = String.length marker in
  let rec go acc from i =
    if i + m > n then List.rev (String.sub text from (n - from) :: acc)
    else if String.sub text i m = marker then go (String.sub text from (i - from) :: acc) (i + m) (i + m)
    else go acc from (i + 1) in
  go [] 0 0

let vector () =
  case "frozen v1 grant vector" (fun () ->
    with_runtime @@ fun runtime ->
    let text = In_channel.with_open_bin "grant_v1_vector.txt" In_channel.input_all in
    assert (String.ends_with ~suffix:"\n" text);
    let text = String.sub text 0 (String.length text - 1) in
    let _, public_key = import runtime G.purpose ~id:"grant-v1-vector" vector_seed in
    let public_raw = ok (C.Signing.public_key_to_bytes runtime public_key) in
    match split text with
    | [] -> failwith "empty vector"
    | head :: grants ->
        assert (head = header public_raw);
        assert (List.length grants = List.length (vector_grants ()));
        List.iteri (fun i bytes ->
          let unattended = List.nth vector_unattended i in
          let expected = fine (List.nth (vector_grants ()) i) in
          let t = fine (G.decode ~unattended bytes) in
          assert (t.G.unsigned = expected);
          assert (String.starts_with ~prefix:(G.text expected ^ "\nsignature=") bytes);
          assert (G.encode t = bytes);
          fine (G.verify runtime public_key t)) grants)

let verify_file public_path grant_path unattended =
  let read path = In_channel.with_open_bin path In_channel.input_all in
  let public_text = String.trim (read public_path) in
  with_runtime @@ fun runtime ->
  let public_key = ok (C.Signing.public_key_of_bytes runtime G.purpose ~id:(key_id G.key_id_text) (b64 public_text)) in
  match Result.bind (G.decode ~unattended (read grant_path)) (fun t ->
      Result.map (fun () -> t) (G.verify runtime public_key t)) with
  | Ok t ->
      Printf.printf "ok %s %d %d\n" (G.class_label t.G.unsigned.grant_class) t.G.unsigned.uses
        (List.length t.G.unsigned.arguments)
  | Error e -> Printf.printf "error %s\n" (G.error_code e)

let () =
  match List.tl (Array.to_list Sys.argv) with
  | ["print-vector"] -> print_vector ()
  | ["verify"; public_path; grant_path] -> verify_file public_path grant_path false
  | ["verify"; public_path; grant_path; "unattended"] -> verify_file public_path grant_path true
  | [] ->
      codec (); verification (); vector ();
      if !failures <> [] then (Printf.printf "%d grant case(s) failed\n" (List.length !failures); exit 1);
      print_endline "grant codec, verification and vector cases passed"
  | _ -> prerr_endline "usage: test_grant [print-vector | verify PUBLIC_KEY_FILE GRANT_FILE [unattended]]"; exit 2
