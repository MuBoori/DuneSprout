(* Single-use signed links on the real listener over the owned PostgreSQL store. *)
module S = Framework_signed_url
module O = Framework_signed_url_once
module C = Framework_crypto
module H = Framework_http.Http
module U = Framework_core.Safe_url
module Pg = Framework_db.Postgres
module Purpose = C.Purpose (struct let name = "fixture.once.a" end) ()
(* A purpose with no slot in the fixture store, for [route_once]'s refusal. *)
module Unslotted = C.Purpose (struct let name = "fixture.once.unslotted" end) ()

let ok = function Ok v -> v | Error _ -> failwith "wire fixture setup"
let url value = ok (U.of_string value)

(* [PORT LOG] serves the qualification links; [PORT LOG bench N] instead issues
   N fresh links for the throughput benchmark, on its own seeded slot.
   [unregistered] composes routes against a store with only slot 1 and prints
   each [route_once] outcome without serving. *)
let unregistered, bench = match Array.to_list Sys.argv with
  | [_; "unregistered"] -> true, None
  | [_; _; _] -> false, None
  | [_; _; _; "bench"; n] when int_of_string n > 0 -> false, Some (int_of_string n)
  | _ -> invalid_arg "usage: wire_fixture PORT LOG [bench N] | wire_fixture unregistered"

let route_outcome = function Ok _ -> "ok" | Error O.Unregistered_purpose -> "unregistered_purpose"

let compose_unregistered env =
  let origin = ok (S.loopback_origin ~port:8080) in
  let now () = Int64.of_float (Unix.gettimeofday ()) in
  let config = ok (Pg.Config.runtime ~max_connections:1 ~checkout_timeout:5.0
    ~uri:(Sys.getenv "FRAMEWORK_TEST_SIGNED_URI") ()) in
  ok (Framework_crypto_bootstrap.with_runtime ~domain_mgr:(Eio.Stdenv.domain_mgr env) (fun runtime ->
    let verifier purpose =
      let _, public = ok (C.Signing.generate runtime purpose ~id:(ok (C.Key_id.make "once-key"))) in
      ok (S.verifier ~runtime ~purpose ~audience:"fixture.once" ~origin ~clock:now [public]) in
    let slotted = ok (S.once_get ~purpose:Purpose.value ~name:"once.slotted" ~path:(url "/slotted")) in
    let unslotted = ok (S.once_get ~purpose:Unslotted.value ~name:"once.unslotted" ~path:(url "/unslotted")) in
    ok (Pg.with_pool ~stdenv:(env :> Caqti_eio.stdenv) config (fun pool ->
      let store = ok (O.store pool ~slots:["fixture.once.a", 1L]) in
      let handler () = H.text "never served" in
      Printf.printf "slotted=%s unslotted=%s\n%!"
        (route_outcome (O.route_once (verifier Purpose.value) store slotted handler))
        (route_outcome (O.route_once (verifier Unslotted.value) store unslotted handler));
      Ok ()));
    Ok ()))

let () = Eio_main.run @@ fun env ->
  if unregistered then compose_unregistered env else
  let port = int_of_string Sys.argv.(1) in
  let origin = ok (S.loopback_origin ~port) in
  let now () = Int64.of_float (Unix.gettimeofday ()) in
  (* A listener whose clock lags the database by ten minutes, twice the late
     link's 300 s lifetime: the link is already 300 s expired by database time
     when issued, and stateless screening on the same lagging clock keeps
     accepting it for 300 s of wall time. *)
  let lagging () = Int64.sub (now ()) 600L in
  let domain_mgr = Eio.Stdenv.domain_mgr env in
  let config = ok (Pg.Config.runtime ~max_connections:2 ~checkout_timeout:5.0
    ~uri:(Sys.getenv "FRAMEWORK_TEST_SIGNED_URI") ()) in
  ok (Framework_crypto_bootstrap.with_runtime ~domain_mgr (fun runtime ->
    let key, public = ok (C.Signing.generate runtime Purpose.value ~id:(ok (C.Key_id.make "once-key"))) in
    let make_issuer clock = ok (S.issuer ~runtime ~purpose:Purpose.value ~audience:"fixture.once" ~origin ~clock key) in
    let make_verifier clock =
      ok (S.verifier ~runtime ~purpose:Purpose.value ~audience:"fixture.once" ~origin ~clock [public]) in
    let show = ok (S.once_get ~purpose:Purpose.value ~name:"once.show" ~path:(url "/once")) in
    let late = ok (S.once_get ~purpose:Purpose.value ~name:"once.late" ~path:(url "/once-late")) in
    let links = match bench with
      | Some n ->
          let issuer = make_issuer now in
          List.init n (fun i -> Printf.sprintf "b%d" i, ok (S.issue_once issuer show ~expires_in:900 ()))
      | None ->
          (* 300 s lifetimes (limit 900 s) leave slow bytecode runs a wide margin. *)
          ["first", ok (S.issue_once (make_issuer now) show ~expires_in:300 ());
           "second", ok (S.issue_once (make_issuer now) show ~expires_in:300 ());
           "late", ok (S.issue_once (make_issuer lagging) late ~expires_in:300 ())] in
    ok (Pg.with_pool ~stdenv:(env :> Caqti_eio.stdenv) config (fun pool ->
      let slot = if bench = None then 1L else 4L in
      let store = ok (O.store pool ~slots:["fixture.once.a", slot]) in
      let app = ok (H.create [
        ok (O.route_once (make_verifier now) store show (fun () -> H.text "consumed"));
        ok (O.route_once (make_verifier lagging) store late (fun () -> H.text "late consumed"));
      ]) in
      let module Log = Framework_core.Scoped_log in
      let logs = open_out_gen [Open_wronly; Open_creat; Open_excl; Open_binary] 0o600 Sys.argv.(2) in
      Fun.protect ~finally:(fun () -> close_out logs) (fun () ->
        let log_sink = Log.Adapter.sink (fun record ->
          List.iter (fun (k, v) -> Printf.fprintf logs "%s=%s " k v) (Log.fields record);
          output_char logs '\n';
          flush logs) in
        Eio.Switch.run (fun sw ->
          let on_listening _ =
            (* The test controller reads the capabilities on an anonymous pipe. *)
            List.iter (fun (name, link) -> Printf.printf "%s %s\n" name (U.to_string link)) links;
            Printf.printf "ready\n%!" in
          ok (Framework_http_bootstrap.run ~sw ~net:(Eio.Stdenv.net env) ~clock:(Eio.Stdenv.mono_clock env)
            ~port ~max_header_bytes:8192 ~on_listening ~log_sink
            ~trace_random:(Eio.Stdenv.secure_random env) app)));
      Ok ()));
    Ok ()))
