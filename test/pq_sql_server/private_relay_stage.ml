module O = Framework_db_pq_operator
module P = O.Private_pair
module B = P.Binding_store
module A = P.Receiver_admission
module Owner = Framework_wal_receiver_startup

let ok = function Ok value -> value | Error _ -> exit 2

let approved system_identifier timeline port server_ca_spki sql_client_ca_spki wal_client_ca_spki =
  let input : P.declaration =
    { primary_host = String.make 32 '1'; standby_host = String.make 32 '2';
      primary_address = "172.30.249.10"; standby_address = "172.30.249.11";
      port = int_of_string port; system_identifier; timeline = Int64.of_string timeline;
      server_dns = "wal-primary.db.test"; physical_role = "fw_wal_receiver";
      client_cn = "framework-wal-receiver"; server_ca_spki; sql_client_ca_spki; wal_client_ca_spki;
      authority = "fixture_policy"; floor_reader = "fw_floor_reader"; endpoint_key = "tested_primary";
      evidence = String.make 96 'e' } in
  let expected = ok (P.fingerprint input) in
  ok (P.approve ~expected input)

let () =
  Eio_main.run @@ fun env ->
  match Array.to_list Sys.argv with
  | [_; "project"; system; timeline; port; server; sql; wal] ->
    let enrollment = approved system timeline port server sql wal in
    let profile = ok (P.Server_guard.project enrollment ~sql_role:"fw_guard_reader"
                        ~database:"postgres" ~client_cn:"guard-client") in
    Printf.printf "%s\n%s\n%s" profile.sha384 profile.enrollment_sha384 profile.snapshot
  | [_; operation; system; timeline; port; server; sql; wal; socket; bundle; sha384; relay_path] ->
    let enrollment = approved system timeline port server sql wal in
    let declaration = P.declaration enrollment in
    let reader_uri user =
      Uri.with_query' (Uri.of_string "postgresql:///")
        ["host", socket; "dbname", "fw_wal_policy"; "user", user]
      |> Uri.to_string in
    if operation = "establish" then (
      let login = "fw_pair_provisioner" in
      let provisioner = ok (B.provisioner ~login ~uri:(reader_uri login)) in
      let stdenv = (env :> Caqti_eio.stdenv) in
      ignore (ok (B.establish ~stdenv provisioner enrollment));
      prerr_endline "established")
    else if operation = "stage" || operation = "serve" then (
      let reader = ok (B.reader ~login:declaration.floor_reader ~uri:(reader_uri declaration.floor_reader)) in
      let generation = ok (O.generation ~sequence:7L ~bundle ~sha384) in
      let policy = ok (A.prepare ~reader ~enrollment ~generation ~attempt_ms:5_000) in
      let config = ok (Owner.read_private Unix.stdin) in
      let outcome =
        if operation = "stage" then
          Owner.stage_private_observed policy ~env ~stop_requested:(fun () -> false)
            ~relay_path ~socket:Unix.stdout config
        else Owner.Private_stage_session
            (Owner.serve_private_observed policy ~env ~stop_requested:(fun () -> false)
               ~relay_path ~socket:Unix.stdout config) in
      match outcome with
      | Owner.Private_staging_disabled -> prerr_endline "staging_disabled"
      | Owner.Private_stage_session (Owner.Admission_refused reason) ->
          prerr_endline (Owner.error_code reason)
      | Owner.Private_stage_session Owner.Relay_refused -> prerr_endline "relay_refused"
      | Owner.Private_stage_session _ -> prerr_endline "unexpected_refusal"; exit 1)
    else exit 2
  | _ -> exit 2
