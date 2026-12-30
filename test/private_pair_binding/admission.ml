module O = Framework_db_pq_operator
module P = O.Private_pair
module A = P.Receiver_admission
module W = O.Wal_receiver

let ok = function Ok value -> value | Error _ -> exit 2
let output = function
  | Ok () -> "admitted"
  | Error A.Invalid -> "invalid"
  | Error A.Forbidden -> "forbidden"
  | Error A.Binding_missing -> "binding_missing"
  | Error A.Binding_mismatch -> "binding_mismatch"
  | Error A.Floor_missing -> "floor_missing"
  | Error A.Revoked -> "revoked"
  | Error A.Unavailable -> "unavailable"
  | Error A.Expired -> "expired"
  | Error A.Consumed -> "consumed"
  | Error A.Identity_mismatch -> "identity_mismatch"

let () =
  Eio_main.run @@ fun env ->
  match Array.to_list Sys.argv with
  | [_; mode; key; address; sequence; ttl; cluster; timeline] ->
    let input : P.declaration =
      { primary_host = String.make 32 '1'; standby_host = String.make 32 '2';
        primary_address = "10.40.1.2"; standby_address = address; port = 6543;
        system_identifier = "123"; timeline = 1L;
        server_dns = "physical-primary.fixture.test"; physical_role = "fw_wal_receiver";
        client_cn = "fixture-wal"; server_ca_spki = String.make 96 'a';
        sql_client_ca_spki = String.make 96 'b'; wal_client_ca_spki = String.make 96 'c';
        authority = "policy_fixture"; floor_reader = "fw_floor_reader"; endpoint_key = key;
        evidence = String.make 96 'e' } in
    let enrollment = ok (P.approve input ~expected:(ok (P.fingerprint input))) in
    let generation = ok (O.generation ~sequence:(Int64.of_string sequence)
                           ~bundle:"/fixture/no-credential-read.bundle" ~sha384:(String.make 96 'a')) in
    let reader = ok (P.Binding_store.reader ~login:(Sys.getenv "FW_BINDING_LOGIN") ~uri:(Sys.getenv "FW_BINDING_URI")) in
    let observed = W.identity ~cluster:(ok (W.cluster_id cluster)) ~timeline:(ok (W.timeline (Int64.of_string timeline))) in
    let result = match A.prepare ~reader ~enrollment ~generation ~attempt_ms:(int_of_string ttl) with
      | Error reason -> output (Error reason)
      | Ok policy ->
        match A.before_connect ~env policy with
        | Error reason -> output (Error reason)
        | Ok attempt ->
          if mode = "hold" || mode = "fresh" then (
            print_endline "prechecked";
            if read_line () <> "continue" then exit 2);
          if mode = "fresh" then (
            print_endline (output (A.after_identity attempt ~observed));
            output (Result.map (fun _ -> ()) (A.before_connect ~env policy)))
          else
            let result = A.after_identity attempt ~observed in
            if mode = "twice" then print_endline (output result);
            output (if mode = "twice" then A.after_identity attempt ~observed else result) in
    print_endline result
  | _ -> exit 2

let _staging_descriptor = A.staging_descriptor
