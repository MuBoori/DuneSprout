module S = Framework_signed_url
module I = Framework_signed_url_internal
module C = Framework_crypto
module H = Framework_http.Http
module U = Framework_core.Safe_url
module Purpose = C.Purpose (struct let name = "fixture.notes.read" end) ()
module Other = C.Purpose (struct let name = "fixture.notes.other" end) ()

let ok = Result.get_ok
let url value = ok (U.of_string value)
let key_id value = ok (C.Key_id.make value)

let () = Eio_main.run @@ fun env ->
  let port = int_of_string Sys.argv.(1) in
  let origin = ok (S.loopback_origin ~port) in
  let other_port = if port = 65535 then 65534 else port+1 in
  let other_origin = ok (S.loopback_origin ~port:other_port) in
  let now = 10000L in
  let domain_mgr = Eio.Stdenv.domain_mgr env in
  ok (Framework_crypto_bootstrap.with_runtime ~domain_mgr (fun runtime ->
    let old_private,old_public = ok (C.Signing.generate runtime Purpose.value ~id:(key_id "key-old")) in
    let new_private,new_public = ok (C.Signing.generate runtime Purpose.value ~id:(key_id "key-new")) in
    let wrong_private,wrong_public = ok (C.Signing.generate runtime Other.value ~id:(key_id "wrong-purpose")) in
    ok (Framework_crypto_bootstrap.with_runtime ~domain_mgr (fun verifier_runtime ->
      let approved original id =
        ok (C.Signing.public_key_to_bytes runtime original)
        |> C.Signing.public_key_of_bytes verifier_runtime Purpose.value ~id:(key_id id) |> ok in
      let old_public = approved old_public "key-old" in
      let new_public = approved new_public "key-new" in
      let retyped_public = approved wrong_public "wrong-purpose" in
      let make_issuer ?(at=now) ?(audience="fixture.notes") ?(origin=origin) key =
        ok (S.issuer ~runtime ~purpose:Purpose.value ~audience ~origin ~clock:(fun () -> at) key) in
      let make_verifier ?(origin=origin) ?(clock=fun () -> now) keys =
        ok (S.verifier ~runtime:verifier_runtime ~purpose:Purpose.value ~audience:"fixture.notes" ~origin ~clock keys) in
      let after first later =
        let observations = ref 0 in
        fun () -> incr observations; if !observations <= first then now else later in
      let primary = make_verifier [old_public;new_public;retyped_public] in
      let rotated = make_verifier [new_public] in
      let misbound = make_verifier ~origin:other_origin [old_public] in
      let rollback = make_verifier ~clock:(after 2 9999L) [old_public] in
      let final_expiry = make_verifier ~clock:(after 1 10060L) [old_public] in
      let show = ok (S.numeric_get ~purpose:Purpose.value ~name:"notes.show" ~prefix:(url "/notes") ~parameter:"id") in
      let slug = ok (S.slug_get ~purpose:Purpose.value ~name:"report.show" ~prefix:(url "/reports") ~parameter:"slug") in
      let index = ok (S.get ~purpose:Purpose.value ~name:"notes.index" ~path:(url "/index")) in
      let gone = ok (S.get ~purpose:Purpose.value ~name:"notes.retired" ~path:(url "/rotated")) in
      let wrong = ok (S.get ~purpose:Purpose.value ~name:"notes.bound" ~path:(url "/bound")) in
      let backward = ok (S.get ~purpose:Purpose.value ~name:"notes.backward" ~path:(url "/backward")) in
      let deadline = ok (S.get ~purpose:Purpose.value ~name:"notes.deadline" ~path:(url "/deadline")) in
      let note_id = Option.get (H.Numeric_id.of_int64 7L) and report = Option.get (H.Slug.of_string "yearly-review") in
      let renamed = ok (S.numeric_get ~purpose:Purpose.value ~name:"notes.renamed" ~prefix:(url "/notes") ~parameter:"id") in
      let wrong_purpose = ok (S.numeric_get ~purpose:Other.value ~name:"notes.show" ~prefix:(url "/notes") ~parameter:"id") in
      let wrong_issuer = ok (S.issuer ~runtime ~purpose:Other.value ~audience:"fixture.notes" ~origin
        ~clock:(fun () -> now) wrong_private) in
      let once_ok = ok (S.once_get ~purpose:Purpose.value ~name:"notes.once_ok" ~path:(url "/once-ok")) in
      let once_down = ok (S.once_get ~purpose:Purpose.value ~name:"notes.once_down" ~path:(url "/once-down")) in
      (* Issued only: a single-use declaration sharing the reusable /index path. *)
      let once_index = ok (S.once_get ~purpose:Purpose.value ~name:"notes.index" ~path:(url "/index")) in
      let links = [
        "once-ok", ok (S.issue_once (make_issuer old_private) once_ok ~expires_in:60 ());
        "once-down", ok (S.issue_once (make_issuer old_private) once_down ~expires_in:60 ());
        (* Correctly signed links whose jti is chosen verbatim: the non-canonical one ends in a
           character that encodes nonzero trailing bits, so only canonical screening refuses it. *)
        "once-jti-canonical", ok (I.Testing.issue_once_with_jti (make_issuer old_private) once_ok
          ~expires_in:60 ~jti:(String.make 42 'Q' ^ "w") ());
        "once-jti-canonical-down", ok (I.Testing.issue_once_with_jti (make_issuer old_private) once_down
          ~expires_in:60 ~jti:(String.make 42 'Q' ^ "w") ());
        "once-jti-noncanonical", ok (I.Testing.issue_once_with_jti (make_issuer old_private) once_ok
          ~expires_in:60 ~jti:(String.make 42 'Q' ^ "x") ());
        "once-jti-noncanonical-down", ok (I.Testing.issue_once_with_jti (make_issuer old_private) once_down
          ~expires_in:60 ~jti:(String.make 42 'Q' ^ "x") ());
        "v1-on-once", ok (S.issue (make_issuer old_private) index ~expires_in:60 ());
        "v2-on-reusable", ok (S.issue_once (make_issuer old_private) once_index ~expires_in:60 ());
        "once-audience", ok (S.issue_once (make_issuer ~audience:"other.app" old_private) once_ok ~expires_in:60 ());
        "once-origin", ok (S.issue_once (make_issuer ~origin:other_origin old_private) once_ok ~expires_in:60 ());
        "once-purpose", ok (S.issue_once wrong_issuer
          (ok (S.once_get ~purpose:Other.value ~name:"notes.once_ok" ~path:(url "/once-ok"))) ~expires_in:60 ());
        "once-expired", ok (S.issue_once (make_issuer ~at:9940L old_private) once_ok ~expires_in:60 ());
        "once-future", ok (S.issue_once (make_issuer ~at:10001L old_private) once_ok ~expires_in:60 ());
        "numeric", ok (S.issue (make_issuer old_private) show ~expires_in:60 note_id);
        "slug", ok (S.issue (make_issuer old_private) slug ~expires_in:60 report);
        "static", ok (S.issue (make_issuer old_private) index ~expires_in:60 ());
        "expired", ok (S.issue (make_issuer ~at:9940L old_private) show ~expires_in:60 note_id);
        "future", ok (S.issue (make_issuer ~at:10001L old_private) show ~expires_in:60 note_id);
        "old", ok (S.issue (make_issuer old_private) gone ~expires_in:60 ());
        "new", ok (S.issue (make_issuer new_private) gone ~expires_in:60 ());
        "audience", ok (S.issue (make_issuer ~audience:"other.app" old_private) show ~expires_in:60 note_id);
        "origin", ok (S.issue (make_issuer ~origin:other_origin old_private) show ~expires_in:60 note_id);
        "bound", ok (S.issue (make_issuer ~origin:other_origin old_private) wrong ~expires_in:60 ());
        "name", ok (S.issue (make_issuer old_private) renamed ~expires_in:60 note_id);
        "purpose", ok (S.issue wrong_issuer wrong_purpose ~expires_in:60 note_id);
        "rollback", ok (S.issue (make_issuer old_private) backward ~expires_in:60 ());
        "final-expiry", ok (S.issue (make_issuer old_private) deadline ~expires_in:60 ());
      ] in
      let ordinary = ok (H.public_get ~name:"ordinary" ~path:(url "/health") ~reason:"Fixture liveness") in
      let app = ok (H.create [
        S.route primary show (fun id -> H.text (Int64.to_string (H.Numeric_id.to_int64 id)));
        S.route primary slug (fun slug -> H.text (H.Slug.to_string slug));
        S.route primary index (fun () -> H.text "index");
        S.route rotated gone (fun () -> H.text "current key");
        S.route misbound wrong (fun () -> H.text "invalid listener binding");
        S.route rollback backward (fun () -> H.text "before clock rollback");
        S.route final_expiry deadline (fun () -> H.text "past final deadline");
        I.route_once_with primary once_ok ~consume:(fun claim ->
          (* Admit only when the claim digests to a 43-character key with the signed expiry. *)
          match I.claim_digest claim with
          | Ok (digest, 10060L) when String.length digest = 43 -> Ok ()
          | Ok _ | Error I.Refused -> Error Framework_http_internal.Contract.Forbidden) (fun () -> H.text "once");
        I.route_once_with primary once_down ~consume:(fun _ -> Error Framework_http_internal.Contract.Unavailable)
          (fun () -> H.text "unreachable");
        H.route ordinary (fun () () -> H.text "healthy");
      ]) in
      let cursor = ok (Framework_core.Cursor_token.of_string "AA") in
      List.iter (fun name ->
        assert (H.url_for_paged_get app ~name ~page:1 ~per_page:10 = None);
        assert (H.url_for_paged_json_api_get app ~name ~page:1 ~per_page:10 = None);
        assert (H.url_for_cursor_get app ~name cursor = None)) ["notes.index"; "notes.show"; "report.show"];
      let module Log = Framework_core.Scoped_log in
      let flags = [Open_wronly; Open_creat; Open_excl; Open_binary] in
      let logs = open_out_gen flags 0o600 Sys.argv.(2) in
      Fun.protect ~finally:(fun () -> close_out logs) (fun () ->
      let log_sink = Log.Adapter.sink (fun record ->
        List.iter (fun (key,value) -> Printf.fprintf logs "%s=%s " key value) (Log.fields record);
        output_char logs '\n';
        flush logs) in
      Eio.Switch.run (fun sw ->
        let on_listening _ =
          (* The test controller reads the capabilities on an anonymous pipe. *)
          List.iter (fun (name,link) -> Printf.printf "%s %s\n" name (U.to_string link)) links;
          Printf.printf "ready\n%!" in
        ok (Framework_http_bootstrap.run ~sw ~net:(Eio.Stdenv.net env) ~clock:(Eio.Stdenv.mono_clock env)
          ~port ~max_header_bytes:8192 ~on_listening ~log_sink
          ~trace_random:(Eio.Stdenv.secure_random env) app)));
      Ok ()));
    Ok ()))
