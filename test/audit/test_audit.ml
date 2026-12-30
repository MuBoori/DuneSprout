(* Pure codec and chain cases. Every case runs and is reported, so a red run
   names each failing case. Keys are generated per run, except the frozen v1
   vector's documented non-secret seed (bytes 0x00..0x1f). *)
module A = Framework_audit
module C = Framework_crypto
module Trace = Framework_core.Trace_id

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
let trace = get (Trace.Adapter.of_storage "0123456789abcdef0123456789abcdef")
let key_id s = ok (C.Key_id.make s)

let draft ?(operation = "migrate") ?(event = A.Intent) () =
  get (A.draft ~application:(get (A.application "framework-demo")) ~version:(get (A.version "0.1.0~dev"))
         ~operation:(get (A.operation operation)) ~effect_kind:A.Database_write
         ~environment:A.Production ~event ~trace)

let outcome () =
  A.Outcome {outcome = A.Failed (get (A.code "audit_unavailable")); exit_status = 4}

let unsigned ?(position = 1L) ?previous ?(login = "framework_audit_writer") ?(id = "audit-test") d =
  A.unsigned ~position ~time_ms:1733529600000L ~login ~key_id:(key_id id) ~previous d

let replace_line message index f =
  String.split_on_char '\n' message |> List.mapi (fun i l -> if i = index then f l else l)
  |> String.concat "\n"
let lines message = String.split_on_char '\n' message

let fake_signature = String.make 3309 '\x5a'
let b64 text = match Base64.decode ~pad:false ~alphabet:Base64.uri_safe_alphabet text with
  | Ok v -> v | Error _ -> failwith "base64"

let codec () =
  case "intent round-trips" (fun () ->
    let u = get (unsigned (draft ())) in
    let m = A.message u in
    assert (A.decode m = Some u);
    assert (A.message (get (A.decode m)) = m);
    assert (List.length (lines m) = 16));
  case "outcome round-trips with a previous signature" (fun () ->
    List.iter (fun event ->
      let u = get (unsigned ~position:2L ~previous:fake_signature (draft ~event ())) in
      assert (A.decode (A.message u) = Some u))
      [outcome (); A.Outcome {outcome = A.Succeeded; exit_status = 0};
       A.Outcome {outcome = A.Fatal; exit_status = 125};
       A.Outcome {outcome = A.Interrupted A.Sigterm; exit_status = 143};
       A.Outcome {outcome = A.Interrupted A.Sigint; exit_status = 130};
       A.Outcome {outcome = A.Refused (get (A.code "audit_full")); exit_status = 4}]);
  let message = lazy (A.message (get (unsigned ~position:2L ~previous:fake_signature (draft ~event:(outcome ()) ())))) in
  let m () = Lazy.force message in
  case "extra field refused" (fun () ->
    assert (A.decode ((m ()) ^ "\nextra=1") = None);
    assert (A.decode ((m ()) ^ "\n") = None);
    assert (A.decode ("\n" ^ (m ())) = None));
  case "missing field refused" (fun () ->
    List.iteri (fun i _ ->
      let without = lines (m ()) |> List.filteri (fun j _ -> j <> i) |> String.concat "\n" in
      assert (A.decode without = None)) (lines (m ())));
  case "reordered fields refused" (fun () ->
    let l = Array.of_list (lines (m ())) in
    for i = 1 to Array.length l - 2 do
      let s = Array.copy l in
      let t = s.(i) in s.(i) <- s.(i + 1); s.(i + 1) <- t;
      assert (A.decode (String.concat "\n" (Array.to_list s)) = None)
    done);
  case "renamed and non-canonical fields refused" (fun () ->
    List.iter (fun (index, f) -> assert (A.decode (replace_line (m ()) index f) = None)) [
      0, (fun _ -> "framework.audit.v2");
      1, (fun _ -> "position=02"); 1, (fun _ -> "position=+2"); 1, (fun _ -> "position= 2");
      1, (fun _ -> "position=0"); 1, (fun _ -> "position=1048577"); 1, (fun _ -> "Position=2");
      2, (fun _ -> "time_ms=1e3"); 2, (fun _ -> "time_ms=-1"); 2, (fun l -> l ^ " ");
      2, (fun _ -> "time_ms=253402300800000");
      3, (fun _ -> "application=Framework"); 4, (fun _ -> "version=.1");
      5, (fun _ -> "operation=9migrate"); 5, (fun _ -> "operation=");
      6, (fun _ -> "effect_kind=read"); 7, (fun _ -> "environment=staging");
      8, (fun _ -> "phase=intent"); 9, (fun _ -> "outcome=succeeded");
      10, (fun _ -> "code=-"); 10, (fun _ -> "code=Audit");
      11, (fun _ -> "exit_status=04"); 11, (fun _ -> "exit_status=256"); 11, (fun _ -> "exit_status=-");
      12, String.uppercase_ascii; 12, (fun _ -> "trace=0123");
      13, (fun _ -> "login=Writer"); 14, (fun _ -> "key_id=Audit");
      15, (fun l -> l ^ "="); 15, (fun _ -> "previous=genesis"); 15, (fun l -> String.sub l 0 100);
      15, (fun l -> l ^ "\r");
      9, (fun _ -> "outcome=operator_note");
    ];
    (* Genesis exactly at position 1. *)
    let first = A.message (get (unsigned (draft ()))) in
    assert (A.decode (replace_line first 1 (fun _ -> "position=2")) = None);
    assert (A.decode (String.concat "\r\n" (lines first)) = None));
  case "embedded newline refused" (fun () ->
    assert (A.operation "mig\nrate" = None);
    assert (A.application "demo\n" = None);
    assert (A.version "1\n2" = None);
    assert (A.code "audit\nfull" = None);
    assert (A.unsigned ~position:1L ~time_ms:0L ~login:"writer\nx" ~key_id:(key_id "k")
              ~previous:None (draft ()) = None);
    assert (A.decode (replace_line (m ()) 5 (fun _ -> "operation=mig\nrate")) = None));
  case "over-length values refused" (fun () ->
    let long n = "a" ^ String.make (n - 1) 'b' in
    assert (A.operation (long 64) <> None && A.operation (long 65) = None);
    assert (A.application (long 64) <> None && A.application (long 65) = None);
    assert (A.version (long 64) <> None && A.version (long 65) = None);
    assert (A.code (long 64) <> None && A.code (long 65) = None);
    assert (A.unsigned ~position:1L ~time_ms:0L ~login:(long 64) ~key_id:(key_id "k")
              ~previous:None (draft ()) = None);
    assert (A.decode (replace_line (m ()) 5 (fun _ -> "operation=" ^ long 65)) = None);
    assert (A.decode (replace_line (m ()) 3 (fun _ -> "application=" ^ long 65)) = None));
  case "field ranges and genesis rule" (fun () ->
    assert (A.draft ~application:(get (A.application "demo")) ~version:(get (A.version "1"))
              ~operation:(get (A.operation "migrate")) ~effect_kind:A.Workspace_write
              ~environment:A.Test ~event:(A.Outcome {outcome = A.Succeeded; exit_status = 256}) ~trace = None);
    assert (unsigned ~position:2L (draft ()) = None);
    assert (unsigned ~position:1L ~previous:fake_signature (draft ()) = None);
    assert (unsigned ~position:0L (draft ()) = None);
    assert (unsigned ~position:1048577L ~previous:fake_signature (draft ()) = None);
    assert (unsigned ~position:2L ~previous:"short" (draft ()) = None);
    assert (A.operation "make:migration" <> None && A.operation "queue:work-v2_x" <> None);
    assert (A.operation "Migrate" = None && A.operation "migrate now" = None);
    assert (A.code "audit_unavailable" <> None && A.code "audit-unavailable" = None))

(* {1 Message v2} *)

let grant_hex = "00112233445566778899aabbccddeeff"
let grant () = get (A.grant_ref ~grant:grant_hex ~key_id:(key_id "framework-operator-1"))

let draft_v2 ?(operation = "notes:list") ?(effect_kind = A.Database_read) ?(event = A.Intent) ?grant () =
  let d = get (A.draft ~application:(get (A.application "framework-demo")) ~version:(get (A.version "0.1.0~dev"))
                 ~operation:(get (A.operation operation)) ~effect_kind ~environment:A.Production ~event ~trace) in
  match grant with Some g -> A.granted g d | None -> d

let unsigned_v2 ?(position = 1L) ?previous ?(id = "audit-test") d =
  A.unsigned_v2 ~position ~time_ms:1733529600000L ~login:"framework_audit_writer" ~key_id:(key_id id) ~previous d

let codec_v2 () =
  case "v2 entries round-trip with and without a grant" (fun () ->
    List.iter (fun d ->
      let u = get (unsigned_v2 d) in
      let m = A.message u in
      assert (List.length (lines m) = 18);
      assert (List.hd (lines m) = "framework.audit.v2");
      assert (A.decode m = Some u);
      assert (A.message (get (A.decode m)) = m))
      [draft_v2 ~grant:(grant ()) (); draft_v2 (); draft_v2 ~effect_kind:A.Database_write ~operation:"migrate" ();
       draft_v2 ~effect_kind:A.External_effect ~operation:"mail:send" ~grant:(grant ()) ();
       draft_v2 ~effect_kind:A.Workspace_write ~event:(A.Outcome {outcome = A.Succeeded; exit_status = 0}) ()];
    let u = get (unsigned_v2 ~position:2L ~previous:fake_signature
                   (draft_v2 ~grant:(grant ()) ~event:(outcome ()) ())) in
    assert (A.decode (A.message u) = Some u));
  case "v2 fields follow key_id in fixed order" (fun () ->
    let m = A.message (get (unsigned_v2 (draft_v2 ~grant:(grant ()) ()))) in
    assert (m = String.concat "\n" [
      "framework.audit.v2"; "position=1"; "time_ms=1733529600000"; "application=framework-demo";
      "version=0.1.0~dev"; "operation=notes:list"; "effect_kind=database_read"; "environment=production";
      "phase=intent"; "outcome=-"; "code=-"; "exit_status=-"; "trace=0123456789abcdef0123456789abcdef";
      "login=framework_audit_writer"; "key_id=audit-test"; "grant=" ^ grant_hex;
      "grant_key=framework-operator-1"; "previous=genesis"]);
    let plain = A.message (get (unsigned_v2 (draft_v2 ~effect_kind:A.Database_write ~operation:"migrate" ()))) in
    assert (List.nth (lines plain) 15 = "grant=-" && List.nth (lines plain) 16 = "grant_key=-"));
  case "the v1 codec refuses grants and the v2 effect kinds" (fun () ->
    assert (unsigned (draft_v2 ~effect_kind:A.Database_write ~operation:"migrate" ~grant:(grant ()) ()) = None);
    assert (unsigned (draft_v2 ()) = None);
    assert (unsigned (draft_v2 ~effect_kind:A.External_effect ()) = None);
    let v1 = A.message (get (unsigned (draft ()))) in
    List.iter (fun value -> assert (A.decode (replace_line v1 6 (fun _ -> "effect_kind=" ^ value)) = None))
      ["database_read"; "external_effect"]);
  case "v2 refusals" (fun () ->
    let m = A.message (get (unsigned_v2 ~position:2L ~previous:fake_signature
                              (draft_v2 ~grant:(grant ()) ~event:(outcome ()) ()))) in
    List.iter (fun (index, f) ->
      match A.decode (replace_line m index f) with
      | None -> ()
      | Some _ -> failwith (Printf.sprintf "accepted line %d" index)) [
      0, (fun _ -> "framework.audit.v1"); 0, (fun _ -> "framework.audit.v3");
      15, (fun _ -> "grant=" ^ String.uppercase_ascii grant_hex); 15, (fun _ -> "grant=0011");
      15, (fun _ -> "grant=-"); 15, (fun _ -> "grant="); 15, (fun l -> l ^ " ");
      16, (fun _ -> "grant_key=-"); 16, (fun _ -> "grant_key=Framework"); 16, (fun _ -> "grant_key=");
      15, (fun _ -> "grant_key=framework-operator-1"); 16, (fun _ -> "grant=" ^ grant_hex);
      6, (fun _ -> "effect_kind=read"); 6, (fun _ -> "effect_kind=Database_read")];
    let plain = A.message (get (unsigned_v2 (draft_v2 ()))) in
    assert (A.decode (replace_line plain 16 (fun _ -> "grant_key=framework-operator-1")) = None);
    (* Reordering grant and grant_key, or moving them after previous. *)
    let l = Array.of_list (lines m) in
    let swapped = Array.copy l in
    swapped.(15) <- l.(16); swapped.(16) <- l.(15);
    assert (A.decode (String.concat "\n" (Array.to_list swapped)) = None);
    let moved = Array.to_list (Array.sub l 0 15) @ [l.(17); l.(15); l.(16)] in
    assert (A.decode (String.concat "\n" moved) = None);
    (* A v2 message relabelled v1 or v1 relabelled v2 has the wrong field count. *)
    assert (A.decode (replace_line (A.message (get (unsigned (draft ())))) 0 (fun _ -> "framework.audit.v2")) = None);
    assert (A.grant_ref ~grant:"0011" ~key_id:(key_id "k") = None);
    assert (A.grant_ref ~grant:(String.uppercase_ascii grant_hex) ~key_id:(key_id "k") = None))

(* Sign a chain of [n] entries with [signer], from position 1. *)
let chain ?(time = Int64.add 1733529600000L) ?(login = fun _ -> "framework_audit_writer") signer n =
  let rec go position previous acc =
    if position > n then List.rev acc else
    let event = if Int64.rem position 2L = 0L then outcome () else A.Intent in
    let u = get (A.unsigned ~position ~time_ms:(time position)
                   ~login:(login position) ~key_id:(A.signer_key_id signer)
                   ~previous (draft ~event ())) in
    let s = ok (A.sign signer u) in
    go (Int64.succ position) (Some (b64 s.signature))
      (s :: acc) in
  go 1L None []

(* Sign entries from position 1; [v2 p] says whether position [p] uses
   message v2 (with a grant on even positions). *)
let mixed ~v2 signer n =
  let rec go position previous acc =
    if position > n then List.rev acc else
    let u =
      if v2 position then
        let grant = if Int64.rem position 2L = 0L then Some (grant ()) else None in
        get (A.unsigned_v2 ~position ~time_ms:(Int64.add 1733529600000L position) ~login:"framework_audit_writer"
               ~key_id:(A.signer_key_id signer) ~previous (draft_v2 ?grant ()))
      else
        get (A.unsigned ~position ~time_ms:(Int64.add 1733529600000L position) ~login:"framework_audit_writer"
               ~key_id:(A.signer_key_id signer) ~previous (draft ())) in
    let s = ok (A.sign signer u) in
    go (Int64.succ position) (Some (b64 s.signature)) (s :: acc) in
  go 1L None []

let invalid = function
  | Error (A.Invalid {position; reason}) -> Some (position, A.reason_code reason)
  | Error (A.Crypto _) -> Some (0L, "crypto")
  | Ok _ -> None

let vector_seed = Bytes.init 32 Char.chr

(* The frozen v2 vector: a granted database_read intent at position 1 and
   an ungranted database_write outcome at position 2, signed with the
   documented non-secret seed 0x00..0x1f under key ID audit-v2-vector. *)
let v2_vector_first ~id =
  get (A.unsigned_v2 ~position:1L ~time_ms:1733529600000L ~login:"framework_audit_writer"
         ~key_id:id ~previous:None (draft_v2 ~grant:(grant ()) ()))
let v2_vector_second ~id previous =
  get (A.unsigned_v2 ~position:2L ~time_ms:1733529600123L ~login:"framework_audit_writer"
         ~key_id:id ~previous
         (draft_v2 ~effect_kind:A.Database_write ~operation:"migrate" ~event:(outcome ()) ()))

let print_v2_vector () =
  Eio_main.run @@ fun env ->
  ok (Framework_crypto_bootstrap.with_runtime ~domain_mgr:(Eio.Stdenv.domain_mgr env) (fun runtime ->
    let id = key_id "audit-v2-vector" in
    let private_key, public_key = ok (Framework_crypto_bootstrap.Provisioning.signing_private_key_of_seed
      runtime A.purpose ~id (Bytes.copy vector_seed)) in
    let signer = A.signer runtime private_key in
    let first = v2_vector_first ~id in
    let s1 = ok (A.sign signer first) in
    let second = v2_vector_second ~id (Some (b64 s1.signature)) in
    let s2 = ok (A.sign signer second) in
    let public = ok (C.Signing.public_key_to_bytes runtime public_key) in
    print_string (String.concat "\n" [
      "# Frozen framework.audit.v2 vector. Seed: the documented non-secret test vector";
      "# bytes 0x00..0x1f, key ID audit-v2-vector. ML-DSA-65 signing is randomized;";
      "# these committed signatures must keep verifying and the messages must stay byte-identical.";
      "public_key_sha256=" ^ Digestif.SHA256.(to_hex (digest_string public));
      "message_1_sha256=" ^ Digestif.SHA256.(to_hex (digest_string (A.message first)));
      "signature_1=" ^ s1.signature;
      "message_2_sha256=" ^ Digestif.SHA256.(to_hex (digest_string (A.message second)));
      "signature_2=" ^ s2.signature; ""]);
    C.Signing.destroy_private_key private_key;
    Ok ()))

let chains runtime =
  let keys id = ok (C.Signing.generate runtime A.purpose ~id:(key_id id)) in
  let private_key, public_key = keys "audit-test" in
  let other_private, _ = keys "audit-other" in
  let impostor_private, _ = keys "audit-test" in
  let signer = A.signer runtime private_key in
  let signed = lazy (chain signer 5L) in
  let entries () = Lazy.force signed in
  let at n = List.nth (entries ()) (n - 1) in
  let with_at n e = List.mapi (fun i x -> if i = n - 1 then e else x) (entries ()) in
  case "valid chain verifies" (fun () ->
    assert (A.verify_chain runtime public_key (entries ()) = Ok 5L);
    assert (A.verify_chain runtime public_key [] = Ok 0L));
  case "modified field reports its position" (fun () ->
    assert (invalid (A.verify_chain runtime public_key (with_at 3 {(at 3) with operation = "rollback"}))
            = Some (3L, "bad_signature"));
    assert (invalid (A.verify_chain runtime public_key (with_at 2 {(at 2) with exit_status = Some 0L}))
            = Some (2L, "bad_signature"));
    assert (invalid (A.verify_chain runtime public_key (with_at 4 {(at 4) with time_ms = 1L}))
            = Some (4L, "bad_signature"));
    assert (invalid (A.verify_chain runtime public_key (with_at 3 {(at 3) with phase = "bogus"}))
            = Some (3L, "malformed")));
  case "deleted entry reports its position" (fun () ->
    assert (invalid (A.verify_chain runtime public_key (List.filteri (fun i _ -> i <> 2) (entries ())))
            = Some (3L, "gap"));
    assert (invalid (A.verify_chain runtime public_key (List.tl (entries ()))) = Some (1L, "gap")));
  case "inserted entry reports its position" (fun () ->
    let forged = {(at 3) with operation = "seed"} in
    let renumbered = List.map (fun (e : A.stored) ->
      if e.position >= 3L then {e with position = Int64.succ e.position} else e) (entries ()) in
    let spliced = List.filteri (fun i _ -> i < 2) renumbered @ [forged] @
                  List.filteri (fun i _ -> i >= 2) renumbered in
    assert (invalid (A.verify_chain runtime public_key spliced) = Some (3L, "bad_signature")));
  case "swapped pair reports the first position" (fun () ->
    let swapped = List.mapi (fun i e -> if i = 1 then at 3 else if i = 2 then at 2 else e) (entries ()) in
    assert (invalid (A.verify_chain runtime public_key swapped) = Some (2L, "gap"));
    let contents = List.mapi (fun i (e : A.stored) ->
      if i = 1 then {(at 3) with position = 2L} else if i = 2 then {(at 2) with position = 3L} else e) (entries ()) in
    assert (invalid (A.verify_chain runtime public_key contents) = Some (2L, "bad_signature")));
  case "wrong key ID reports its position" (fun () ->
    let other = A.signer runtime other_private in
    let first = List.filteri (fun i _ -> i < 3) (entries ()) in
    let previous = Some (b64 (at 3).signature) in
    let u = get (A.unsigned ~position:4L ~time_ms:1733529600004L ~login:"framework_audit_writer"
                   ~key_id:(A.signer_key_id other) ~previous (draft ())) in
    let foreign = ok (A.sign other u) in
    assert (invalid (A.verify_chain runtime public_key (first @ [foreign])) = Some (4L, "wrong_key"));
    (* A different key that claims the expected ID fails its signature. *)
    let impostor = A.signer runtime impostor_private in
    let u = get (A.unsigned ~position:4L ~time_ms:1733529600004L ~login:"framework_audit_writer"
                   ~key_id:(A.signer_key_id impostor) ~previous (draft ())) in
    assert (invalid (A.verify_chain runtime public_key (first @ [ok (A.sign impostor u)]))
            = Some (4L, "bad_signature")));
  case "pages continue the chain and the head is checked" (fun () ->
    let page1, page2 = List.filteri (fun i _ -> i < 2) (entries ()), List.filteri (fun i _ -> i >= 2) (entries ()) in
    let state = match A.verify_page runtime public_key A.genesis page1 with
      | Ok s -> s | Error _ -> failwith "first page" in
    assert (A.verified state = 2L);
    let state = match A.verify_page runtime public_key state page2 with
      | Ok s -> s | Error _ -> failwith "second page" in
    assert (A.verified state = 5L);
    let last = A.last_signature state in
    assert (last = Some (at 5).signature);
    let time = (at 5).time_ms in
    assert (A.check_head state ~position:5L ~last_signature:last ~last_time_ms:time = Ok ());
    assert (invalid (A.check_head state ~position:6L ~last_signature:last ~last_time_ms:time)
            = Some (6L, "head_mismatch"));
    assert (invalid (A.check_head state ~position:5L ~last_signature:(Some (at 4).signature) ~last_time_ms:time)
            = Some (5L, "head_mismatch"));
    (* A head time other than the last entry's, later or earlier, is a mismatch. *)
    assert (invalid (A.check_head state ~position:5L ~last_signature:last ~last_time_ms:(Int64.add time 1000000000L))
            = Some (5L, "head_mismatch"));
    assert (invalid (A.check_head state ~position:5L ~last_signature:last ~last_time_ms:(Int64.pred time))
            = Some (5L, "head_mismatch"));
    assert (A.check_head A.genesis ~position:0L ~last_signature:None ~last_time_ms:0L = Ok ());
    assert (invalid (A.check_head A.genesis ~position:0L ~last_signature:None ~last_time_ms:1L)
            = Some (0L, "head_mismatch"));
    (* A page that restarts the chain is a gap at the expected position. *)
    assert (invalid (A.verify_page runtime public_key state page1) = Some (6L, "gap")));
  case "signed time must not decrease along the chain" (fun () ->
    let base = 1733529600000L in
    let equal = chain ~time:(fun _ -> base) signer 3L in
    assert (A.verify_chain runtime public_key equal = Ok 3L);
    let earlier = chain ~time:(fun p -> if p = 3L then base else Int64.add base (Int64.mul p 10L)) signer 4L in
    assert (invalid (A.verify_chain runtime public_key earlier) = Some (3L, "time_order")));
  case "an entry signed for another login is refused when the login is known" (fun () ->
    let other = chain ~login:(fun p -> if p = 4L then "framework_audit_other" else "framework_audit_writer")
        signer 5L in
    assert (A.verify_chain runtime public_key other = Ok 5L);
    assert (invalid (A.verify_chain ~login:"framework_audit_writer" runtime public_key other)
            = Some (4L, "wrong_login"));
    assert (A.verify_chain ~login:"framework_audit_writer" runtime public_key (entries ()) = Ok 5L));
  case "v1 entries followed by v2 entries verify" (fun () ->
    let entries = mixed ~v2:(fun p -> p > 2L) signer 5L in
    assert (List.map (fun (e : A.stored) -> e.message_version) entries = [1; 1; 2; 2; 2]);
    assert ((List.nth entries 3).grant = Some grant_hex);
    assert ((List.nth entries 3).grant_key = Some "framework-operator-1");
    assert ((List.nth entries 2).grant = None && (List.nth entries 0).grant_key = None);
    assert (A.verify_chain runtime public_key entries = Ok 5L);
    assert (A.verify_chain runtime public_key (mixed ~v2:(fun _ -> true) signer 4L) = Ok 4L));
  case "a v1 entry after a v2 entry is version_order" (fun () ->
    let entries = mixed ~v2:(fun p -> p = 2L || p = 3L) signer 4L in
    assert (invalid (A.verify_chain runtime public_key entries) = Some (4L, "version_order"));
    let entries = mixed ~v2:(fun p -> p = 1L) signer 2L in
    assert (invalid (A.verify_chain runtime public_key entries) = Some (2L, "version_order")));
  case "stored v2 grant columns are signed" (fun () ->
    let entries = mixed ~v2:(fun _ -> true) signer 4L in
    let at n = List.nth entries (n - 1) in
    let with_at n e = List.mapi (fun i x -> if i = n - 1 then e else x) entries in
    assert (invalid (A.verify_chain runtime public_key
                       (with_at 2 {(at 2) with grant = Some "00112233445566778899aabbccddeefe"}))
            = Some (2L, "bad_signature"));
    assert (invalid (A.verify_chain runtime public_key (with_at 2 {(at 2) with grant = None; grant_key = None}))
            = Some (2L, "bad_signature"));
    assert (invalid (A.verify_chain runtime public_key (with_at 2 {(at 2) with grant_key = None}))
            = Some (2L, "malformed"));
    assert (invalid (A.verify_chain runtime public_key (with_at 2 {(at 2) with message_version = 1}))
            = Some (2L, "malformed"));
    assert (invalid (A.verify_chain runtime public_key (with_at 3 {(at 3) with message_version = 3}))
            = Some (3L, "malformed")));
  case "stored signatures are canonical base64url" (fun () ->
    let e = at 2 in
    assert (String.length e.signature = 4412);
    assert (invalid (A.verify_chain runtime public_key (with_at 2 {e with signature = e.signature ^ "="}))
            = Some (2L, "malformed")));
  case "frozen v1 vector is byte-stable" (fun () ->
    let vector = In_channel.with_open_bin "audit_v1_vector.txt" In_channel.input_all
      |> String.split_on_char '\n' |> List.filter_map (fun line ->
        match String.index_opt line '=' with
        | Some i -> Some (String.sub line 0 i, String.sub line (i + 1) (String.length line - i - 1))
        | None -> None) in
    let field name = List.assoc name vector in
    let private_key, public_key = ok (Framework_crypto_bootstrap.Provisioning.signing_private_key_of_seed
      runtime A.purpose ~id:(key_id "audit-v1-vector") (Bytes.copy vector_seed)) in
    let public = ok (C.Signing.public_key_to_bytes runtime public_key) in
    assert (Digestif.SHA256.(to_hex (digest_string public)) = field "public_key_sha256");
    let first = get (A.unsigned ~position:1L ~time_ms:1733529600000L ~login:"framework_audit_writer"
                       ~key_id:(key_id "audit-v1-vector") ~previous:None (draft ())) in
    let expected_first = String.concat "\n" [
      "framework.audit.v1"; "position=1"; "time_ms=1733529600000"; "application=framework-demo";
      "version=0.1.0~dev"; "operation=migrate"; "effect_kind=database_write"; "environment=production";
      "phase=intent"; "outcome=-"; "code=-"; "exit_status=-"; "trace=0123456789abcdef0123456789abcdef";
      "login=framework_audit_writer"; "key_id=audit-v1-vector"; "previous=genesis"] in
    assert (A.message first = expected_first);
    let frozen = field "signature_1" in
    let raw = b64 frozen in
    let second = get (A.unsigned ~position:2L ~time_ms:1733529600123L ~login:"framework_audit_writer"
                        ~key_id:(key_id "audit-v1-vector") ~previous:(Some raw) (draft ~event:(outcome ()) ())) in
    assert (Digestif.SHA256.(to_hex (digest_string (A.message second))) = field "message_2_sha256");
    let stored_first = {(ok (A.sign (A.signer runtime private_key) first)) with signature = frozen} in
    let stored_second = {(ok (A.sign (A.signer runtime private_key) second)) with signature = field "signature_2"} in
    assert (A.verify_chain runtime public_key [stored_first; stored_second] = Ok 2L);
    (* Signing is randomized: a fresh signature differs but verifies. *)
    let fresh = ok (A.sign (A.signer runtime private_key) first) in
    assert (fresh.signature <> frozen);
    assert (A.verify_chain runtime public_key [fresh] = Ok 1L);
    C.Signing.destroy_private_key private_key);
  case "frozen v2 vector is byte-stable" (fun () ->
    let vector = In_channel.with_open_bin "audit_v2_vector.txt" In_channel.input_all
      |> String.split_on_char '\n' |> List.filter_map (fun line ->
        match String.index_opt line '=' with
        | Some i when not (String.starts_with ~prefix:"#" line) ->
            Some (String.sub line 0 i, String.sub line (i + 1) (String.length line - i - 1))
        | Some _ | None -> None) in
    let field name = List.assoc name vector in
    let id = key_id "audit-v2-vector" in
    let private_key, public_key = ok (Framework_crypto_bootstrap.Provisioning.signing_private_key_of_seed
      runtime A.purpose ~id (Bytes.copy vector_seed)) in
    let public = ok (C.Signing.public_key_to_bytes runtime public_key) in
    assert (Digestif.SHA256.(to_hex (digest_string public)) = field "public_key_sha256");
    let first = v2_vector_first ~id and second = v2_vector_second ~id (Some (b64 (field "signature_1"))) in
    assert (Digestif.SHA256.(to_hex (digest_string (A.message first))) = field "message_1_sha256");
    assert (A.message first = String.concat "\n" [
      "framework.audit.v2"; "position=1"; "time_ms=1733529600000"; "application=framework-demo";
      "version=0.1.0~dev"; "operation=notes:list"; "effect_kind=database_read"; "environment=production";
      "phase=intent"; "outcome=-"; "code=-"; "exit_status=-"; "trace=0123456789abcdef0123456789abcdef";
      "login=framework_audit_writer"; "key_id=audit-v2-vector"; "grant=" ^ grant_hex;
      "grant_key=framework-operator-1"; "previous=genesis"]);
    assert (Digestif.SHA256.(to_hex (digest_string (A.message second))) = field "message_2_sha256");
    let signer = A.signer runtime private_key in
    let stored_first = {(ok (A.sign signer first)) with signature = field "signature_1"} in
    let stored_second = {(ok (A.sign signer second)) with signature = field "signature_2"} in
    assert (A.verify_chain runtime public_key [stored_first; stored_second] = Ok 2L);
    C.Signing.destroy_private_key private_key)

let run_cases () =
  codec ();
  codec_v2 ();
  Eio_main.run (fun env ->
    match Framework_crypto_bootstrap.with_runtime ~domain_mgr:(Eio.Stdenv.domain_mgr env)
            (fun runtime -> chains runtime; Ok ()) with
    | Ok () -> ()
    | Error e -> failures := ("crypto runtime " ^ C.Error.code e) :: !failures);
  match !failures with
  | [] -> print_endline "Audit codec, chain and frozen v1 and v2 vectors verified."
  | failed -> Printf.printf "%d audit cases failed\n" (List.length failed); exit 1

let () =
  match List.tl (Array.to_list Sys.argv) with
  | ["print-v2-vector"] -> print_v2_vector ()
  | [] -> run_cases ()
  | _ -> prerr_endline "usage: test_audit [print-v2-vector]"; exit 2
