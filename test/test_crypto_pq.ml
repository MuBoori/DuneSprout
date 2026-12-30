open Framework_crypto
module B = Framework_crypto_bootstrap
module P = B.Provisioning
module Session = Purpose (struct let name = "session" end) ()
module Reset = Purpose (struct let name = "reset" end) ()
module I = Framework_crypto_internal

external known_secret : I.Native.context -> Kem.shared_secret -> string -> bool = "test_pq_known_secret"

let get = function Ok x -> x | Error e -> Alcotest.fail (Error.code e)
let error expected = function
  | Error e -> Alcotest.(check string) "error" (Error.code expected) (Error.code e)
  | Ok _ -> Alcotest.fail "unexpected success"
let check name value = Alcotest.(check bool) name true value
let same label a b = check label (String.equal a b)
let id = get (Key_id.make "key_1")
let check_id label id = same label "key_1" (Key_id.to_string id)
let fixture file member = Yojson.Basic.Util.member member (Yojson.Basic.from_file ("fixtures/crypto/" ^ file))
let field data key = Hex.to_string (`Hex (Yojson.Basic.Util.(member key data |> to_string)))
let with_env f () = Eio_main.run @@ fun env ->
  get (B.with_runtime ~domain_mgr:(Eio.Stdenv.domain_mgr env) (fun rt -> f env rt; Ok ()))
let with_runtime f = with_env (fun _ rt -> f rt)
let change str =
  let bytes = Bytes.of_string str in
  Bytes.set_uint8 bytes 0 (Bytes.get_uint8 bytes 0 lxor 1);
  Bytes.to_string bytes

let kem_vectors = with_runtime @@ fun rt ->
  List.iter (fun name ->
    let v = fixture "mlkem768.json" name in
    let seed = field v "seed_hex" in
    let priv, pub = get (P.kem_private_key_of_seed rt ~id (Bytes.of_string seed)) in
    same "published public key" (field v "public_key_hex") (get (Kem.public_key_to_bytes rt pub));
    check_id "private ID" (Kem.private_key_id priv);
    check_id "public ID" (Kem.public_key_id pub);
    let stored_id, exported = get (P.kem_private_key_to_seed rt priv) in
    check_id "exported ID" stored_id;
    same "FIPS seed order" seed (Bytes.to_string exported);
    Bytes.fill exported 0 64 '\000';
    same "independent seed exports" seed (Bytes.to_string (snd (get (P.kem_private_key_to_seed rt priv))));
    if name = "seed_decapsulation" then (
      let ct = get (Kem.ciphertext_of_bytes (field v "ciphertext_hex")) in
      let secret = get (Kem.decapsulate rt priv ct) in
      check "BoringSSL known secret" (known_secret (I.Runtime.context rt) secret (field v "shared_secret_hex"));
      let modified = get (Kem.ciphertext_of_bytes (change (Kem.ciphertext_to_bytes ct))) in
      let reject () = get (Kem.decapsulate rt priv modified) in
      let first = reject () in
      check "independent FIPS rejection result"
        (known_secret (I.Runtime.context rt) first (field v "modified_shared_secret_hex"));
      check "stable implicit rejection" (get (Kem.equal_secret rt first (reject ())));
      check "rejection differs" (not (get (Kem.equal_secret rt first secret))))) ["key_generation"; "seed_decapsulation"]

let signing_vectors = with_env @@ fun env rt ->
  let v = fixture "mldsa65.json" "key_generation" in
  let seed = field v "seed_hex" in
  let priv, pub = get (P.signing_private_key_of_seed rt Session.value ~id (Bytes.of_string seed)) in
  same "published public key" (field v "public_key_hex") (get (Signing.public_key_to_bytes rt pub));
  check_id "private ID" (Signing.private_key_id priv);
  check_id "public ID" (Signing.public_key_id pub);
  let stored_id, exported = get (P.signing_private_key_to_seed rt priv) in
  check_id "exported ID" stored_id;
  same "FIPS seed" seed (Bytes.to_string exported);
  Bytes.fill exported 0 32 '\000';
  same "fresh seed" seed (Bytes.to_string (snd (get (P.signing_private_key_to_seed rt priv))));
  let message = "interop\000message" in
  let sign () = get (Signing.sign rt Session.value priv message) |> Signing.signature_to_bytes in
  let sig1 = sign () in
  check "hedged signatures" (sig1 <> sign ());
  let dir = Filename.temp_dir "framework-pq-cli-" "" in
  let path = Filename.concat dir in
  let write name data = Out_channel.with_open_bin (path name) (fun ch -> output_string ch data) in
  Fun.protect ~finally:(fun () -> Array.iter (fun f -> Sys.remove (path f)) (Sys.readdir dir); Unix.rmdir dir) @@ fun () ->
  write "message" message; write "wrapper.sig" sig1; write "seed" (Hex.show (Hex.of_string seed));
  let kem_seed = field (fixture "mlkem768.json" "key_generation") "seed_hex" in
  let kem_private, kem_public = get (P.kem_private_key_of_seed rt ~id (Bytes.of_string kem_seed)) in
  let ciphertext, shared = get (Kem.encapsulate rt kem_public) in
  write "kem_seed" (Hex.show (Hex.of_string kem_seed));
  write "wrapper.ct" (Kem.ciphertext_to_bytes ciphertext);
  let run_cli script = Eio.Process.run (Eio.Stdenv.process_mgr env) ["python3"; script; dir] in
  run_cli "test_crypto_pq_cli.py";
  let read name = In_channel.with_open_bin (path name) In_channel.input_all in
  check "CLI decapsulates wrapper ciphertext" (known_secret (I.Runtime.context rt) shared (read "decap.secret"));
  let cli_ct = get (Kem.ciphertext_of_bytes (read "cli.ct")) in
  let decapsulated = get (Kem.decapsulate rt kem_private cli_ct) in
  check "wrapper decapsulates CLI ciphertext" (known_secret (I.Runtime.context rt) decapsulated (read "encap.secret"));
  let signature = read "cli.sig"
                  |> Signing.signature_of_bytes Session.value |> get in
  check "wrapper verifies CLI" (get (Signing.verify rt Session.value pub ~message signature));
  run_cli "test_crypto_pq_cli_loader.py"

let bounds = with_runtime @@ fun rt ->
  List.iter (fun n -> error Error.Invalid_input (P.kem_private_key_of_seed rt ~id (Bytes.create n))) [63;65;2400];
  List.iter (fun n -> error Error.Invalid_input (P.signing_private_key_of_seed rt Session.value ~id (Bytes.create n))) [31;33;4032];
  List.iter (fun n -> error Error.Invalid_input (Kem.public_key_of_bytes rt ~id (String.make n 'x'))) [1183;1185];
  List.iter (fun n -> error Error.Invalid_input (Signing.public_key_of_bytes rt Session.value ~id (String.make n 'x'))) [1951;1953];
  List.iter (fun n -> error Error.Invalid_input (Kem.ciphertext_of_bytes (String.make n 'x'))) [1087;1089];
  List.iter (fun n -> error Error.Invalid_input (Signing.signature_of_bytes Session.value (String.make n 'x'))) [3308;3310];
  error Error.Invalid_input (Kem.public_key_of_bytes rt ~id (String.make 1184 '\255'));
  let priv, pub = get (Signing.generate rt Session.value ~id) in
  let message = String.make 1048576 'x' in
  let signature = get (Signing.sign rt Session.value priv message) in
  check "maximum exact" (get (Signing.verify rt Session.value pub ~message signature));
  error Error.Invalid_input (Signing.sign rt Session.value priv (message ^ "x"));
  error Error.Invalid_input (Signing.verify rt Session.value pub ~message:(message ^ "x") signature);
  check "changed message" (not (get (Signing.verify rt Session.value pub ~message:"" signature)));
  let corrupted = Signing.signature_to_bytes signature |> change |> Signing.signature_of_bytes Session.value |> get in
  check "changed signature" (not (get (Signing.verify rt Session.value pub ~message corrupted)));
  let rebound = get (Signing.signature_of_bytes Reset.value (Signing.signature_to_bytes signature)) in
  let rebound_key = get (Signing.public_key_of_bytes rt Reset.value ~id (get (Signing.public_key_to_bytes rt pub))) in
  check "cryptographic context" (not (get (Signing.verify rt Reset.value rebound_key ~message rebound)))

let ownership () = Eio_main.run @@ fun env ->
  let run f = B.with_runtime ~domain_mgr:(Eio.Stdenv.domain_mgr env) f in
  let message = "portable" in
  let vector = fixture "mlkem768.json" "seed_decapsulation" in
  let rt, priv, pub, sigpriv, sigpub, shared, ctwire, sigwire, seed, public, sigpublic = get (run (fun rt ->
    let priv, pub = get (P.kem_private_key_of_seed rt ~id (Bytes.of_string (field vector "seed_hex"))) in
    let sigpriv, sigpub = get (Signing.generate rt Session.value ~id) in
    let seed = snd (get (P.kem_private_key_to_seed rt priv)) in
    let portable_ct = get (Kem.ciphertext_of_bytes (field vector "ciphertext_hex")) in
    let signature = get (Signing.sign rt Session.value sigpriv message) in
    Signing.destroy_private_key sigpriv; Signing.destroy_private_key sigpriv;
    check "public verifies after private destroy" (get (Signing.verify rt Session.value sigpub ~message signature));
    error Error.Closed (Signing.sign rt Session.value sigpriv message);
    Kem.destroy_private_key priv; Kem.destroy_private_key priv;
    let ct, shared = get (Kem.encapsulate rt pub) in
    error Error.Closed (Kem.decapsulate rt priv ct);
    get (run (fun other ->
      error Error.Closed (Kem.encapsulate other pub);
      error Error.Closed (Signing.public_key_to_bytes other sigpub);
      error Error.Closed (Kem.equal_secret other shared shared); Ok ()));
    Ok (rt, priv, pub, sigpriv, sigpub, shared, Kem.ciphertext_to_bytes portable_ct, signature, seed,
        get (Kem.public_key_to_bytes rt pub), get (Signing.public_key_to_bytes rt sigpub)))) in
  error Error.Closed (Kem.public_key_to_bytes rt pub);
  error Error.Closed (Signing.verify rt Session.value sigpub ~message sigwire);
  get (run (fun live ->
    error Error.Closed (Kem.encapsulate live pub);
    error Error.Closed (Signing.public_key_to_bytes live sigpub);
    let priv, _ = get (P.kem_private_key_of_seed live ~id seed) in
    let pub = get (Kem.public_key_of_bytes live ~id public) in
    let sigpub = get (Signing.public_key_of_bytes live Session.value ~id sigpublic) in
    check_id "imported KEM ID" (Kem.public_key_id pub);
    check_id "imported signing ID" (Signing.public_key_id sigpub);
    check "portable signature" (get (Signing.verify live Session.value sigpub ~message sigwire));
    let parsed = get (Kem.ciphertext_of_bytes ctwire) in
    let recovered = get (Kem.decapsulate live priv parsed) in
    check "portable ciphertext yields the BoringSSL known secret"
      (known_secret (I.Runtime.context live) recovered (field vector "shared_secret_hex"));
    let local_ct, local = get (Kem.encapsulate live pub) in
    check "reimported keypair" (get (Kem.equal_secret live local (get (Kem.decapsulate live priv local_ct))));
    Kem.destroy_shared_secret recovered; Kem.destroy_shared_secret recovered;
    error Error.Closed (Kem.equal_secret live local recovered);
    Signing.destroy_public_key sigpub; Signing.destroy_public_key sigpub;
    error Error.Closed (Signing.verify live Session.value sigpub ~message sigwire);
    Kem.destroy_public_key pub; Kem.destroy_public_key pub;
    error Error.Closed (Kem.encapsulate live pub); Ok ()));
  Kem.destroy_private_key priv; Kem.destroy_public_key pub; Kem.destroy_shared_secret shared;
  Signing.destroy_private_key sigpriv; Signing.destroy_public_key sigpub

let queued_snapshots = with_runtime @@ fun rt ->
  let ready, started = Eio.Promise.create () and hold, release = Eio.Promise.create () in
  let kem = fixture "mlkem768.json" "key_generation" and dsa = fixture "mldsa65.json" "key_generation" in
  let ks = Bytes.of_string (field kem "seed_hex") and ds = Bytes.of_string (field dsa "seed_hex") in
  Eio.Switch.run @@ fun sw ->
  Eio.Fiber.fork ~sw (fun () -> ignore (get (I.Worker.run (I.Runtime.worker rt)
    (fun () -> Eio.Promise.resolve started (); Eio.Promise.await hold) ~dispose:ignore)));
  Eio.Promise.await ready;
  let kp = Eio.Fiber.fork_promise ~sw (fun () -> get (P.kem_private_key_of_seed rt ~id ks)) in
  let dp = Eio.Fiber.fork_promise ~sw (fun () -> get (P.signing_private_key_of_seed rt Session.value ~id ds)) in
  Bytes.fill ks 0 64 '\000'; Bytes.fill ds 0 32 '\000';
  Eio.Promise.resolve release ();
  let _, pub = Eio.Promise.await_exn kp and _, sigpub = Eio.Promise.await_exn dp in
  same "KEM snapshot before queuing" (field kem "public_key_hex") (get (Kem.public_key_to_bytes rt pub));
  same "signing snapshot before queuing" (field dsa "public_key_hex") (get (Signing.public_key_to_bytes rt sigpub))

let racing_destroy = with_runtime @@ fun rt ->
  let message = String.make 1048576 'm' in
  for _ = 1 to 16 do
    let priv, pub = get (Signing.generate rt Session.value ~id) in
    Eio.Switch.run (fun sw ->
      let signing = Eio.Fiber.fork_promise ~sw (fun () -> Signing.sign rt Session.value priv message) in
      let destroyer = Domain.spawn (fun () -> Signing.destroy_private_key priv) in
      match Eio.Promise.await_exn signing with
      | Error Error.Closed -> Domain.join destroyer
      | result ->
        Domain.join destroyer;
        check "in-flight signature remains valid" (get (Signing.verify rt Session.value pub ~message (get result))));
    error Error.Closed (Signing.sign rt Session.value priv "")
  done

let () = Alcotest.run "Crypto PQ" ["fixed profiles", List.map (fun (name, test) -> Alcotest.test_case name `Quick test)
  ["KEM seed and known decapsulation", kem_vectors; "signing seed and bidirectional PQ CLI", signing_vectors;
   "validation, message bounds, purpose", bounds; "ownership, destruction and portability", ownership;
   "queued seed snapshots", queued_snapshots; "concurrent destroy", racing_destroy]]
