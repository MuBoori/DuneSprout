module P = Framework_db_pq_operator.Private_pair

let ok = function Ok value -> value | Error _ -> failwith "expected approval"
let denied expected = function Error reason when reason = expected -> () | _ -> failwith "expected refusal"

let declaration : P.declaration =
  { primary_host = String.make 32 '1'; standby_host = String.make 32 '2';
    primary_address = "10.40.1.2"; standby_address = "10.40.1.3"; port = 6543;
    system_identifier = "18446744073709551615"; timeline = 4294967295L;
    server_dns = "physical-primary.fixture.test"; physical_role = "fw_wal_receiver";
    client_cn = "fixture-wal"; server_ca_spki = String.make 96 'a';
    sql_client_ca_spki = String.make 96 'b'; wal_client_ca_spki = String.make 96 'c';
    authority = "standby_policy"; floor_reader = "fw_floor_reader"; endpoint_key = "primary_wal";
    evidence = String.make 96 'e' }

let approved input = ok (P.approve ~expected:(ok (P.fingerprint input)) input)

let () =
  assert (ok (P.fingerprint declaration) =
    "3c50e33c5411eedd192c9a56d530dad3a6c45d1d65abc78a44ee4910c3bef4f7c84d7274a04d1e19b93e4c1b42de9941");
  let enrollment = approved declaration in
  assert (P.declaration enrollment = declaration);
  assert (P.primary_socket enrollment ~address:"10.40.1.2" ~port:6543);
  assert (not (P.primary_socket enrollment ~address:"10.40.1.2" ~port:5432));
  assert (not (P.primary_socket enrollment ~address:"10.40.1.3" ~port:6543));
  assert (P.standby_address enrollment ~address:"10.40.1.3");
  assert (not (P.standby_address enrollment ~address:"10.40.1.2"));
  assert (not (P.standby_address enrollment ~address:"10.40.1.03"));
  assert (P.same_enrollment enrollment (approved declaration));
  List.iter (fun candidate ->
      denied P.Approval_mismatch (P.approve ~expected:(ok (P.fingerprint declaration)) candidate);
      denied P.Authority_reuse (P.check_binding ~previous:enrollment (approved candidate)))
    [{ declaration with evidence = String.make 96 'd' };
     { declaration with port = 6544 }; { declaration with timeline = 1L };
     { declaration with standby_address = "192.168.9.2" };
     { declaration with wal_client_ca_spki = String.make 96 'f' };
     { declaration with floor_reader = "fw_other_reader" }];
  assert (P.check_binding ~previous:enrollment enrollment = Ok ());
  assert (P.check_binding ~previous:enrollment (approved { declaration with endpoint_key = "second" }) = Ok ());
  List.iter (fun primary_address -> denied P.Invalid_endpoint
      (P.fingerprint { declaration with primary_address }))
    ["127.0.0.1"; "0.0.0.0"; "10.40.1.02"; "10.40.1.2/32"; "10.40.1.256";
     "172.15.1.2"; "172.32.1.2"; "224.1.2.3"; "8.8.8.8"; "::ffff:10.40.1.2";
     "physical-primary.fixture.test"; declaration.standby_address];
  denied P.Invalid_endpoint (P.fingerprint { declaration with port = 0 });
  denied P.Invalid_endpoint (P.fingerprint { declaration with port = 65536 });
  denied P.Invalid_identity (P.fingerprint { declaration with timeline = 0L });
  denied P.Invalid_identity (P.fingerprint { declaration with system_identifier = "18446744073709551616" });
  denied P.Invalid_evidence (P.fingerprint { declaration with standby_host = declaration.primary_host });
  denied P.Invalid_evidence (P.fingerprint { declaration with evidence = String.make 96 'E' });
  denied P.Invalid_credential (P.fingerprint { declaration with server_dns = "10.40.1.2" });
  List.iter (fun physical_role -> denied P.Invalid_credential (P.fingerprint { declaration with physical_role }))
    ["all"; "sameuser"; "samerole"; "samegroup"; "replication"];
  List.iter (fun client_cn -> denied P.Invalid_credential (P.fingerprint { declaration with client_cn }))
    ["9reader"; "-reader"; "_reader"; "a,b"; "a=b"; "Upper"];
  ignore (approved { declaration with client_cn = "wal_reader-2" });
  denied P.Invalid_credential (P.fingerprint { declaration with client_cn = "bad\000name" });
  denied P.Invalid_authority (P.fingerprint { declaration with endpoint_key = "a/b" });
  denied P.Invalid_authority (P.fingerprint { declaration with floor_reader = declaration.physical_role });
  denied P.Invalid_credential (P.fingerprint { declaration with wal_client_ca_spki = declaration.sql_client_ca_spki });
  denied P.Approval_mismatch (P.approve ~expected:"short" declaration);
  print_endline "Approved offline private-pair enrollment and exact refusal controls."

let () =
  let enrollment = approved declaration in
  let stage = P.Server_guard.project enrollment
      ~sql_role:"fw_sql_reader" ~database:"postgres" ~client_cn:"fixture-sql" |> ok in
  assert (String.starts_with ~prefix:"version=3\n" stage.snapshot);
  assert (String.ends_with ~suffix:"\n" stage.snapshot && String.length stage.sha384 = 96);
  let changed = ok (P.Server_guard.project enrollment
      ~sql_role:"fw_sql_reader" ~database:"other_db" ~client_cn:"fixture-sql") in
  assert (changed.sha384 <> stage.sha384);
  List.iter (fun (sql_role, database, client_cn) ->
      denied P.Invalid_credential (P.Server_guard.project enrollment ~sql_role ~database ~client_cn))
    [("fw_wal_receiver", "postgres", "fixture-sql");
     ("fw_sql_reader", "postgres", "fixture-wal");
     ("all", "postgres", "fixture-sql"); ("fw_sql_reader", "replication", "fixture-sql")]
