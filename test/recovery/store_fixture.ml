module C = Framework_crypto
module R = Account_recovery
module Pg = Framework_db.Postgres
module M = Framework_migrate.Migration
let ok = Result.get_ok
let email address = Option.get (Account_model.Email.of_string address)
let owner = email "existing@example.test"
let unknown = email "not-registered@example.test"
let stdenv env = (env :> Caqti_eio.stdenv)
let runtime env run =
  ok (Framework_crypto_bootstrap.with_runtime ~domain_mgr:(Eio.Stdenv.domain_mgr env)
    ~workers:1 ~max_waiting:2 (fun runtime -> run runtime; Ok ()))
let with_pool env name user run =
  let config = ok (Pg.Config.local_runtime ~user ~uri:(Sys.getenv name) ()) in
  ok (Pg.with_pool ~stdenv:(stdenv env) config (fun pool -> run pool; Ok ()))
let digest runtime =
  let token = ok (C.Token.create runtime R.Reset.value) in
  ok (C.Token.digest runtime token)
let password runtime =
  let token = ok (C.Token.create runtime R.Reset.value) in
  let wire = ok (Framework_crypto_bootstrap.Provisioning.token_to_wire runtime token) in
  let input = ok (C.Password.input wire) in
  input, ok (C.Password.hash runtime input)
let issue pool who digest =
  Pg.Unit_of_work.run (Pg.unit_of_work pool) (fun work -> R.issue ~pool ~work ~email:who digest)
let exercise env =
  runtime env @@ fun crypto ->
  let initial, verifier = password crypto in
  let replacement, record = password crypto in
  let owner_id = ref None in
  with_pool env "FRAMEWORK_TEST_SETUP_URI" "framework_account_setup" (fun setup ->
    owner_id := Some (ok (Account_credentials.Provisioning.insert setup ~email:owner ~password:verifier)));
  with_pool env "FRAMEWORK_TEST_ACCOUNT_URI" "framework_account" @@ fun login_pool ->
  with_pool env "FRAMEWORK_TEST_RECOVERY_URI" "framework_account_recovery" @@ fun pool ->
  let one = digest crypto and two = digest crypto and rolled_back = digest crypto in
  assert (issue pool unknown one = Ok false);
  assert (R.redeem ~pool one ~replacement:record = Ok false);
  assert (issue pool owner one = Ok true);
  let previous = Option.get (ok (Account_credentials.find login_pool owner)) in
  assert (Account_credentials.id previous = Option.get !owner_id);
  assert (ok (C.Password.verify crypto initial (Option.get (Account_credentials.eligible_record previous))));
  let aborted = Pg.Unit_of_work.run (Pg.unit_of_work pool) (fun work ->
    assert (R.issue ~pool ~work ~email:owner rolled_back = Ok true);
    Error Framework_db.Error.Rollback_only) in
  assert (aborted = Error Framework_db.Error.Rollback_only);
  assert (R.redeem ~pool rolled_back ~replacement:record = Ok false);
  assert (issue pool owner two = Ok true);
  assert (R.redeem ~pool one ~replacement:record = Ok false);
  let left,right = Eio.Fiber.pair (fun () -> R.redeem ~pool two ~replacement:record)
    (fun () -> R.redeem ~pool two ~replacement:record) in
  assert ((left,right) = (Ok true, Ok false) || (left,right) = (Ok false, Ok true));
  assert (R.redeem ~pool two ~replacement:record = Ok false);
  let current = Option.get (ok (Account_credentials.find login_pool owner)) in
  assert (Account_credentials.version previous <> Account_credentials.version current);
  let updated = Option.get (Account_credentials.eligible_record current) in
  assert (ok (C.Password.verify crypto replacement updated));
  assert (not (ok (C.Password.verify crypto initial updated)));
  let expiring = digest crypto in
  assert (issue pool owner expiring = Ok true);
  print_endline "EXPIRY_READY";
  ignore (read_line ());
  assert (R.redeem ~pool expiring ~replacement:record = Ok false);
  print_endline "Concurrent single use, rollback, replacement, and expiry verified.";
  let unknown_commit = digest crypto in
  assert (issue pool owner unknown_commit = Ok true);
  print_endline "COMMIT_READY";
  ignore (read_line ());
  with_pool env "FRAMEWORK_TEST_RECOVERY_ACK_URI" "framework_account_recovery" (fun proxy ->
    assert (R.redeem ~pool:proxy unknown_commit ~replacement:record = Error Framework_db.Error.Commit_unknown));
  assert (R.redeem ~pool unknown_commit ~replacement:record = Ok false);
  print_endline "Lost redemption acknowledgement remained unknown."

let exercise_delivery env =
  let module D = Account_recovery_delivery in
  let module O = R.Outbox in
  let module M = Framework_mail in
  runtime env @@ fun crypto ->
  runtime env @@ fun passwords ->
  with_pool env "FRAMEWORK_TEST_RECOVERY_URI" "framework_account_recovery" @@ fun pool ->
  let key = ok (C.Encryption.generate_key crypto O.Purpose.value ~id:(ok (C.Key_id.make "fixture"))) in
  let keys = ok (C.Encryption.keyring ~current:key ~previous:[]) in
  let from = Option.get (M.mailbox "no-reply@example.test") in
  assert (D.bind ~pool ~token_runtime:crypto ~password_runtime:crypto ~keys ~from = Error D.Invalid_configuration);
  let service = ok (D.bind ~pool ~token_runtime:crypto ~password_runtime:passwords ~keys ~from) in
  assert (D.request service ~email:unknown = Ok ());
  let _,captured = ok (Mail_testing.with_capture ~capacity:1 (fun sender ->
    assert (D.dispatch_one service sender = Ok D.Idle))) in
  assert (captured = []);
  assert (D.request service ~email:owner = Ok ());
  print_endline "SEALED_READY";
  ignore (read_line ());
  let next = ok (C.Encryption.generate_key crypto O.Purpose.value ~id:(ok (C.Key_id.make "next-fixture"))) in
  let keys = ok (C.Encryption.keyring ~current:next ~previous:[key]) in
  let service = ok (D.bind ~pool ~token_runtime:crypto ~password_runtime:passwords ~keys ~from) in
  let missing = Filename.concat (Sys.getenv "FRAMEWORK_TEST_SOCKET") "nonexistent_fixture_mail" in
  let sendmail = ok (Mail_bootstrap.config ~executable:missing ~timeout_seconds:0.2) in
  let cwd = Eio.Path.(Eio.Stdenv.fs env / Sys.getenv "FRAMEWORK_TEST_SOCKET") in
  ok (Mail_bootstrap.with_sendmail ~process_mgr:(Eio.Stdenv.process_mgr env)
    ~clock:(Eio.Stdenv.clock env) ~cwd sendmail (fun sender ->
      assert (D.dispatch_one service sender = Ok D.Requeued)));
  let _,messages = ok (Mail_testing.with_capture ~capacity:1 (fun sender ->
    assert (D.dispatch_one service sender = Ok D.Handed_off);
    assert (D.dispatch_one service sender = Ok D.Idle))) in
  let mime = match messages with [message] -> message | _ -> failwith "wrong recovery capture count" in
  let payload = String.split_on_char '\n' mime |> List.map String.trim in
  let encoded = payload |> List.drop_while ((<>) "") |> List.tl |> String.concat "" in
  let raw = ok (Base64.decode encoded) |> String.split_on_char '\n' |> List.map String.trim in
  let token = List.nth raw 2 in
  let input = ok (C.Password.input "Fixture-generated replacement for encrypted delivery") in
  assert (D.redeem service ~token ~password:input = Ok true);
  assert (D.redeem service ~token ~password:input = Ok false);
  assert (D.request service ~email:owner = Ok ());
  print_endline "TAMPER_READY";
  ignore (read_line ());
  let _,captured = ok (Mail_testing.with_capture ~capacity:1 (fun sender ->
    assert (D.dispatch_one service sender = Error D.Crypto_unavailable);
    assert (D.dispatch_one service sender = Ok D.Idle))) in
  assert (captured = []);
  C.Encryption.destroy_key next;
  C.Encryption.destroy_key key;
  print_endline "Encrypted outbox retry, capture, redemption and tamper rejection verified."

let exercise_claim_unknown env =
  let module D = Account_recovery_delivery in
  let module O = R.Outbox in
  runtime env @@ fun tokens ->
  runtime env @@ fun passwords ->
  let key = ok (C.Encryption.generate_key tokens O.Purpose.value ~id:(ok (C.Key_id.make "claim-fixture"))) in
  let keys = ok (C.Encryption.keyring ~current:key ~previous:[]) in
  let from = Option.get (Framework_mail.mailbox "no-reply@example.test") in
  let bind pool = ok (D.bind ~pool ~token_runtime:tokens ~password_runtime:passwords ~keys ~from) in
  with_pool env "FRAMEWORK_TEST_RECOVERY_URI" "framework_account_recovery" @@ fun pool ->
  let service = bind pool in
  assert (D.request service ~email:owner = Ok ());
  print_endline "CLAIM_READY";
  ignore (read_line ());
  with_pool env "FRAMEWORK_TEST_RECOVERY_ACK_URI" "framework_account_recovery" (fun proxy ->
    let service = bind proxy in
    let outcome,captured = ok (Mail_testing.with_capture ~capacity:1 (D.dispatch_one service)) in
    assert (outcome = Error (D.Storage_failed Framework_db.Error.Commit_unknown) && captured = []));
  let outcome,captured = ok (Mail_testing.with_capture ~capacity:1 (D.dispatch_one service)) in
  assert (outcome = Ok D.Idle && captured = []);
  C.Encryption.destroy_key key;
  print_endline "Lost outbox claim acknowledgement did not release mail."

let migrate env =
  let migration = M20261204100000_create_account_recovery.migration in
  let outbox = M20261204100001_add_recovery_mail_outbox.migration in
  let admission = M20261204100002_add_account_recovery_admission.migration in
  let manifest = M.manifest (M.entries Demo_data.App_migrations.manifest @ [migration;outbox;admission]) in
  let config = ok (Pg.Config.migration ~uri:(Sys.getenv "FRAMEWORK_TEST_MIGRATION_URI") ()) in
  ignore (ok (Framework_migrate.Migrator.up ~stdenv:(stdenv env) config manifest));
  print_endline "Applied recovery fixture migration."

let () = Eio_main.run @@ fun env -> match Sys.argv.(1) with
  | "migrate" -> migrate env
  | "exercise" -> exercise env
  | "delivery" -> exercise_delivery env
  | "claim-unknown" -> exercise_claim_unknown env
  | _ -> invalid_arg "unknown recovery fixture mode"
