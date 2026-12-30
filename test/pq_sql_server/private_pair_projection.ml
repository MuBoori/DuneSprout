module P = Framework_db_pq_operator.Private_pair

let ok = function Ok value -> value | Error _ -> failwith "fixture projection refused"

let () =
  match Array.to_list Sys.argv with
  | [_; port; server_ca_spki; sql_client_ca_spki; wal_client_ca_spki] ->
    let input : P.declaration =
      { primary_host = String.make 32 '1'; standby_host = String.make 32 '2';
        primary_address = "10.40.1.2"; standby_address = "10.40.1.3";
        port = int_of_string port; system_identifier = "123"; timeline = 1L;
        server_dns = "wal-primary.db.test"; physical_role = "fw_wal_receiver";
        client_cn = "framework-wal-receiver"; server_ca_spki; sql_client_ca_spki; wal_client_ca_spki;
        authority = "fixture_policy"; floor_reader = "fw_floor_reader"; endpoint_key = "primary";
        evidence = String.make 96 'e' } in
    let expected = ok (P.fingerprint input) in
    let enrollment = ok (P.approve ~expected input) in
    let projected = ok (P.Server_guard.project enrollment ~sql_role:"fw_guard_reader"
                          ~database:"postgres" ~client_cn:"guard-client") in
    Printf.printf "%s\n%s\n%s" projected.sha384 projected.enrollment_sha384 projected.snapshot
  | _ -> exit 2
