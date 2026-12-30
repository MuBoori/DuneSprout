open Framework_crypto
module B = Framework_crypto_bootstrap
module P = B.Provisioning
module E = Encryption
module I = Framework_crypto_internal
module Archive = Purpose (struct let name = "notes.archive" end) ()
module Other = Purpose (struct let name = "notes.other" end) ()

let get = function Ok x -> x | Error e -> Alcotest.fail (Error.code e)
let error expected = function
  | Ok _ -> Alcotest.fail "unexpected success"
  | Error e -> Alcotest.(check string) "error" (Error.code expected) (Error.code e)
let check label = Alcotest.(check bool) label true
let same label a b = check label (String.equal a b)
let id text = get (Key_id.make text)
let parse = E.envelope_of_bytes Archive.value
let generate rt label = get (E.generate_key rt Archive.value ~id:(id label))
let ring current = get (E.keyring ~current ~previous:[])
let fixture () = Yojson.Basic.from_file "fixtures/crypto/envelope-v1.json"
let field v name = Hex.to_string (`Hex Yojson.Basic.Util.(to_string (member (name ^ "_hex") v)))
let runtime env f = get (B.with_runtime ~domain_mgr:(Eio.Stdenv.domain_mgr env) (fun rt -> Ok (f rt)))
let provision rt purpose master = get (P.encryption_key_of_master rt purpose ~id:(id "archive-2026") master)

let fixture_and_portability () = Eio_main.run @@ fun env ->
  let v = fixture () in
  let wire = field v "envelope" and context = field v "context" in
  let master = Bytes.of_string (field v "master_key") and plain = field v "plaintext" in
  let old_rt, key, portable, copy = runtime env (fun rt ->
    let key = provision rt Archive.value master in
    let parsed = get (parse wire) in
    same "wire" wire (E.envelope_to_bytes parsed);
    same "independent envelope" plain (get (E.open_ rt (ring key) ~context parsed));
    let label, copy = get (P.encryption_key_to_master rt key) in
    same "ID" "archive-2026" (Key_id.to_string label);
    Bytes.fill copy 0 32 '\000';
    let _, copy = get (P.encryption_key_to_master rt key) in
    same "fresh export" (field v "master_key") (Bytes.to_string copy);
    rt, key, parsed, copy) in
  error Error.Closed (E.keyring ~current:key ~previous:[]);
  error Error.Closed (P.encryption_key_to_master old_rt key);
  runtime env (fun rt ->
    let current = provision rt Archive.value copy in
    error Error.Closed (E.keyring ~current ~previous:[key]);
    error Error.Closed (P.encryption_key_to_master rt key);
    same "portable independently produced wire" plain (get (E.open_ rt (ring current) ~context portable)));
  E.destroy_key key; E.destroy_key key;
  same "expired metadata" "archive-2026" (Key_id.to_string (E.key_id key))

let tampering () = Eio_main.run @@ fun env -> runtime env @@ fun rt ->
  let v = fixture () in
  let wire = field v "envelope" and context = field v "context" in
  let key purpose = provision rt purpose (Bytes.of_string (field v "master_key")) in
  let keys = ring (key Archive.value) in
  let reject raw = error Error.Authentication_failed
      (Result.bind (parse raw) (E.open_ rt keys ~context)) in
  for length = 0 to String.length wire - 1 do reject (String.sub wire 0 length) done;
  String.iteri (fun i c ->
    let changed = Bytes.of_string wire in
    Bytes.set_uint8 changed i (Char.code c lxor 1);
    reject (Bytes.to_string changed)) wire;
  (* Select a real alternate ID with exactly the same master and purpose. *)
  let alternate = get (P.encryption_key_of_master rt Archive.value ~id:(id "archive-2027")
    (Bytes.of_string (field v "master_key"))) in
  let renamed = Bytes.of_string wire in
  Bytes.blit_string "archive-2027" 0 renamed 5 12;
  error Error.Authentication_failed (E.open_ rt (ring alternate) ~context (get (parse (Bytes.to_string renamed))));
  let env = get (parse wire) in
  List.iter (fun bad -> error Error.Authentication_failed (E.open_ rt keys ~context:bad env))
    [""; context ^ "x"; String.make 4097 'c'];
  error Error.Authentication_failed (E.open_ rt (ring (generate rt "unknown")) ~context env);
  error Error.Authentication_failed (E.open_ rt (ring (generate rt "archive-2026")) ~context env);
  let rebound = get (E.envelope_of_bytes Other.value wire) in
  error Error.Authentication_failed (E.open_ rt (ring (key Other.value)) ~context rebound);
  List.iter (fun raw -> error Error.Authentication_failed (parse raw))
    ["FWC\001\000" ^ String.make 60 'x'; "FWC\001\033" ^ String.make 93 'x';
     "FWC\001\001A" ^ String.make 60 'x'; "FWC\002\001a" ^ String.make 60 'x';
     "FWC\001\001a" ^ String.make (60 + 1048577) 'x']

let bounds_and_entropy () = Eio_main.run @@ fun env -> runtime env @@ fun rt ->
  let keys = ring (generate rt (String.make 32 'z')) in
  let context = String.make 4096 '\255' in
  let seal = E.seal rt keys ~context in
  let now () = Eio.Time.Mono.now (Eio.Stdenv.mono_clock env) in
  let ms a b = Mtime.Span.to_float_ns (Mtime.span a b) /. 1_000_000. in
  List.iter (fun text ->
    let started = now () in
    let env = get (seal text) in
    let sealed = now () in
    let wire = E.envelope_to_bytes env in
    Alcotest.(check int) "wire size" (97 + String.length text) (String.length wire);
    let reopened = get (parse wire) in
    let opening = now () in
    let restored = get (E.open_ rt keys ~context reopened) in
    let finished = now () in
    same "round trip" text restored;
    Printf.printf "%d-byte payload + %d-byte envelope overhead: seal %.3f ms, open %.3f ms\n%!"
      (String.length text) (String.length wire - String.length text) (ms started sealed) (ms opening finished))
    [""; String.make 1048576 'p'];
  let first = E.envelope_to_bytes (get (seal "")) and second = E.envelope_to_bytes (get (seal "")) in
  check "fresh salt" (String.sub first 37 32 <> String.sub second 37 32);
  check "fresh nonce" (String.sub first 69 12 <> String.sub second 69 12);
  error Error.Invalid_input (seal (String.make 1048577 'x'));
  error Error.Invalid_input (E.seal rt keys ~context:(context ^ "x") "");
  List.iter (fun n -> error Error.Invalid_input
    (P.encryption_key_of_master rt Archive.value ~id:(id "id") (Bytes.create n))) [0;31;33]

let rotation () = Eio_main.run @@ fun env -> runtime env @@ fun rt ->
  let current = generate rt "current" and old = generate rt "old" and older = generate rt "older" in
  let seal ring = get (E.seal rt ring ~context:"" "v") in
  let old_wire = seal (ring old) and older_wire = seal (ring older) in
  let keys = get (E.keyring ~current ~previous:[old;older]) in
  let read env = E.open_ rt keys ~context:"" env in
  let check_read env = same "retained read" "v" (get (read env)) in
  let new_wire = seal keys in
  same "writes current ID" "current" (String.sub (E.envelope_to_bytes new_wire) 5 7);
  List.iter check_read [new_wire;old_wire;older_wire];
  let duplicate_id = generate rt "old" in
  error Error.Invalid_input (E.keyring ~current ~previous:[old;duplicate_id]);
  error Error.Invalid_input (E.keyring ~current ~previous:[current]);
  let seven = List.init 7 (fun n -> generate rt (string_of_int n)) in
  ignore (get (E.keyring ~current ~previous:seven));
  error Error.Invalid_input (E.keyring ~current ~previous:(older :: seven));
  let rec cycle = old :: cycle in
  error Error.Invalid_input (E.keyring ~current ~previous:cycle);
  runtime env (fun foreign ->
    error Error.Closed (E.keyring ~current ~previous:[generate foreign "foreign"]);
    error Error.Closed (E.seal foreign keys ~context:"" "");
    error Error.Closed (E.open_ foreign keys ~context:"" old_wire));
  Domain.join (Domain.spawn (fun () ->
    error Error.Closed (E.keyring ~current ~previous:[]);
    error Error.Closed (E.open_ rt keys ~context:"" new_wire)));
  E.destroy_key old; E.destroy_key old;
  error Error.Closed (E.keyring ~current ~previous:[old]);
  error Error.Closed (read old_wire);
  check_read older_wire; check_read (seal keys);
  E.destroy_key current;
  error Error.Closed (E.keyring ~current ~previous:[]);
  error Error.Closed (E.seal rt keys ~context:"" "");
  error Error.Closed (read new_wire);
  check_read older_wire

let queued_snapshot () = Eio_main.run @@ fun env ->
  get (B.with_runtime ~domain_mgr:(Eio.Stdenv.domain_mgr env) ~max_waiting:1 @@ fun rt ->
    let v = fixture () and keys = ring (generate rt "current") in
    let input = Bytes.of_string (field v "master_key") in
    let ready, started = Eio.Promise.create () and wait, release = Eio.Promise.create () in
    Eio.Switch.run (fun sw ->
      Eio.Fiber.fork ~sw (fun () -> ignore (get (I.Worker.run (I.Runtime.worker rt) ~dispose:ignore
        (fun () -> Eio.Promise.resolve started (); Eio.Promise.await wait))));
      Eio.Promise.await ready;
      let pending = Eio.Fiber.fork_promise ~sw (fun () -> provision rt Archive.value input) in
      Bytes.fill input 0 32 '\255';
      error Error.Busy (E.seal rt keys ~context:"" "");
      error Error.Invalid_input (E.seal rt keys ~context:(String.make 4097 'x') "");
      Eio.Promise.resolve release ();
      let key = Eio.Promise.await_exn pending in
      same "snapshot before queuing" (field v "master_key")
        (Bytes.to_string (snd (get (P.encryption_key_to_master rt key)))));
    Ok ())

let waiting_key_and_cancellation () = Eio_main.run @@ fun env ->
  get (B.with_runtime ~domain_mgr:(Eio.Stdenv.domain_mgr env) ~max_waiting:2 @@ fun rt ->
    let selected = generate rt "selected" and retired = generate rt "retired" in
    let keys = get (E.keyring ~current:selected ~previous:[retired]) in
    let envelope = get (E.seal rt keys ~context:"" "value") in
    let ready, started = Eio.Promise.create () and wait, release = Eio.Promise.create () in
    Eio.Switch.run (fun sw ->
      Eio.Fiber.fork ~sw (fun () -> ignore (get (I.Worker.run (I.Runtime.worker rt) ~dispose:ignore
        (fun () -> Eio.Promise.resolve started (); Eio.Promise.await wait))));
      Eio.Promise.await ready;
      let pending = Eio.Fiber.fork_promise ~sw (fun () -> E.open_ rt keys ~context:"" envelope) in
      Eio.Fiber.first
        (fun () -> ignore (E.seal rt keys ~context:"" "cancelled"); Alcotest.fail "unexpected completion")
        (fun () -> ());
      error Error.Busy (E.open_ rt keys ~context:"" envelope);
      E.destroy_key selected;
      Eio.Promise.resolve release ();
      error Error.Closed (Eio.Promise.await_exn pending));
    ignore (get (E.seal rt (ring retired) ~context:"" ""));
    Ok ())

let () = Alcotest.run "Encryption" ["envelopes", List.map (fun (name,test) -> Alcotest.test_case name `Quick test)
  ["independent fixture and portability", fixture_and_portability; "tampering and framing", tampering;
   "bounds and entropy", bounds_and_entropy; "rotation and lifecycle", rotation; "queued snapshot and admission", queued_snapshot;
   "queued destroy and cancellation", waiting_key_and_cancellation]]
