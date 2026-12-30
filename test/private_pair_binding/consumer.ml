module P = Framework_db_pq_operator.Private_pair
module B = P.Binding_store

let ok = function Ok value -> value | Error _ -> exit 2

let () =
  Eio_main.run @@ fun env ->
  let stdenv = (env :> Caqti_eio.stdenv) in
  match Array.to_list Sys.argv with
  | [_; operation; endpoint_key; address; floor_reader] ->
    let input : P.declaration =
      { primary_host = String.make 32 '1'; standby_host = String.make 32 '2';
        primary_address = "10.40.1.2"; standby_address = address; port = 6543;
        system_identifier = "123"; timeline = 1L;
        server_dns = "physical-primary.fixture.test"; physical_role = "fw_wal_receiver";
        client_cn = "fixture-wal"; server_ca_spki = String.make 96 'a';
        sql_client_ca_spki = String.make 96 'b'; wal_client_ca_spki = String.make 96 'c';
        authority = "policy_fixture"; floor_reader; endpoint_key;
        evidence = String.make 96 'e' } in
    let enrollment = ok (P.approve input ~expected:(ok (P.fingerprint input))) in
    let uri = Sys.getenv "FW_BINDING_URI" and login = Sys.getenv "FW_BINDING_LOGIN" in
    let decision =
      match operation with
      | "establish" ->
        Result.map (function B.Inserted -> "inserted" | B.Already_bound -> "already_bound")
          (Result.bind (B.provisioner ~login ~uri)
             (fun cap -> B.establish ~stdenv cap enrollment))
      | "verify" ->
        Result.map (fun () -> "verified")
          (Result.bind (B.reader ~login ~uri)
             (fun cap -> B.verify ~stdenv cap enrollment))
      | _ -> exit 2 in
    print_endline (match decision with
        | Ok result -> result
        | Error B.Invalid -> "invalid"
        | Error B.Forbidden -> "forbidden"
        | Error B.Missing -> "missing"
        | Error B.Conflict -> "conflict"
        | Error B.Commit_unknown -> "commit_unknown"
        | Error B.Unavailable -> "unavailable")
  | _ -> exit 2
