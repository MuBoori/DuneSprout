module O = Framework_db_pq_operator
module W = O.Wal_receiver

let ok = Result.get_ok
let generation sequence bundle digit =
  ok (O.generation ~sequence ~bundle ~sha384:(String.make 96 digit))

let () =
  let private_directory, open_directory, aliased_directory = Sys.argv.(1), Sys.argv.(2), Sys.argv.(3) in
  let receiver = ok (W.private_receiver ~directory:private_directory) in
  List.iter (fun directory -> assert (W.private_receiver ~directory = Error W.Invalid_receiver))
    [open_directory; aliased_directory; private_directory ^ "/.s.PGSQL.5432"; "relative"];
  let system = ok (W.cluster_id "18446744073709551615") in
  let timeline = ok (W.timeline 4294967295L) in
  assert (W.cluster_id "18446744073709551616" = Error W.Invalid_identity);
  assert (W.cluster_id "01" = Error W.Invalid_identity);
  assert (W.cluster_id "0" = Error W.Invalid_identity);
  assert (W.timeline 0L = Error W.Invalid_identity);
  assert (W.timeline 4294967296L = Error W.Invalid_identity);
  let pin = W.identity ~cluster:system ~timeline in
  let sql = generation 8L "/operator/sql.bin" 'a' in
  let wal = generation 9L "/operator/wal.bin" 'b' in
  let primary ?(sql_role="app") ?(physical_role="replicator") ?(revoked_through=8L) generation =
    W.approve_primary ~sql_role ~sql_generation:sql ~physical_role ~generation ~revoked_through in
  assert (primary ~physical_role:"app" wal = Error W.Role_conflict);
  assert (primary ~physical_role:"host=x" wal = Error W.Invalid_role);
  assert (primary sql = Error W.Generation_conflict);
  assert (primary (generation 9L "/operator/wal.bin" 'a') = Error W.Generation_conflict);
  assert (primary (generation 9L "/operator/sql.bin" 'b') = Error W.Generation_conflict);
  assert (primary ~revoked_through:9L wal = Error W.Revoked_generation);
  let early_approval = ok (primary ~revoked_through:2L wal) in
  let primary = ok (primary wal) in
  assert (W.reconnect ~retries:9 ~initial_ms:100 ~maximum_ms:350 = Error W.Invalid_reconnect);
  assert (W.reconnect ~retries:3 ~initial_ms:500 ~maximum_ms:350 = Error W.Invalid_reconnect);
  let reconnect = ok (W.reconnect ~retries:3 ~initial_ms:100 ~maximum_ms:350) in
  let early_policy = W.make ~primary:early_approval ~pin ~receiver ~reconnect in
  let check role floor = W.check_primary early_policy ~physical_role:role ~generation:wal ~revoked_through:floor in
  assert (check "replicator" 4L = Ok ());
  assert (check "replicator" 3L = Error W.Generation_refused);
  assert (check "app" 9L = Error W.Generation_refused);
  assert (check "replicator" 4L = Ok ());
  let revoke = Domain.spawn (fun () -> check "replicator" 9L) in
  let concurrent = check "replicator" 6L in
  assert (concurrent = Ok () || concurrent = Error W.Generation_refused);
  assert (Domain.join revoke = Error W.Generation_refused);
  assert (check "replicator" 6L = Error W.Generation_refused);
  let policy = W.make ~primary ~pin ~receiver ~reconnect in
  assert (W.check_primary policy ~physical_role:"replicator" ~generation:wal ~revoked_through:8L = Ok ());
  assert (W.check_primary policy ~physical_role:"app" ~generation:wal ~revoked_through:8L = Error W.Generation_refused);
  assert (W.check_primary policy ~physical_role:"replicator" ~generation:sql ~revoked_through:8L = Error W.Generation_refused);
  assert (W.check_primary policy ~physical_role:"replicator" ~generation:wal ~revoked_through:7L = Error W.Generation_refused);
  assert (W.check_primary policy ~physical_role:"replicator" ~generation:wal ~revoked_through:9L = Error W.Generation_refused);
  assert (W.check_primary policy ~physical_role:"replicator" ~generation:wal ~revoked_through:8L = Error W.Generation_refused);
  assert (W.check_receiver policy ~directory:private_directory = Ok ());
  assert (W.check_receiver policy ~directory:aliased_directory = Error W.Receiver_refused);
  Unix.chmod private_directory 0o755;
  assert (W.check_receiver policy ~directory:private_directory = Error W.Receiver_refused);
  Unix.chmod private_directory 0o700;
  Unix.rename private_directory (private_directory ^ "-retired");
  Unix.mkdir private_directory 0o700;
  assert (W.check_receiver policy ~directory:private_directory = Error W.Receiver_refused);
  let other_system = ok (W.cluster_id "18446744073709551614") in
  let other_timeline = ok (W.timeline 4294967294L) in
  assert (W.check_identity policy pin = Ok ());
  assert (W.check_identity policy (W.identity ~cluster:other_system ~timeline) = Error W.Cluster_mismatch);
  assert (W.check_identity policy (W.identity ~cluster:system ~timeline:other_timeline) = Error W.Timeline_mismatch);
  let first = W.start policy in
  let retry state delay =
    match W.after_failure state W.Transport_lost with
    | W.Retry {delay_ms; attempt} -> assert (delay_ms = delay); attempt
    | W.Stop _ -> assert false in
  let second = match W.after_clean_disconnect first with
    | W.Retry {delay_ms=100; attempt} -> attempt
    | _ -> assert false in
  let last = retry (retry second 200) 350 in
  assert (W.after_failure last W.Transport_lost = W.Stop W.Reconnect_exhausted);
  assert (W.after_clean_disconnect last = W.Stop W.Reconnect_exhausted);
  assert (W.after_failure first W.Wal_removed = W.Stop W.Fresh_base_backup_required);
  assert (W.after_failure first W.Unknown = W.Stop W.Inspect_current_state);
  assert (W.after_failure first W.Timeline_mismatch = W.Stop W.Timeline_refused);
  assert (W.after_failure first W.Cluster_mismatch = W.Stop W.Cluster_refused);
  assert (W.after_failure first W.Peer_refused = W.Stop W.Peer_authentication_failed);
  assert (W.after_failure first W.Protocol_refused = W.Stop W.Protocol_rejected);
  assert (W.after_failure first W.Generation_refused = W.Stop W.Primary_policy_refused);
  assert (W.after_failure first W.Receiver_refused = W.Stop W.Receiver_policy_refused);
  let reconnect = ok (W.reconnect ~retries:0 ~initial_ms:100 ~maximum_ms:100) in
  let single = W.start (W.make ~primary ~pin ~receiver ~reconnect) in
  assert (W.after_failure single W.Transport_lost = W.Stop W.Reconnect_exhausted);
  print_endline "WAL receiver policy: distinct authority, exact pins, private endpoint and bounded recovery passed."
