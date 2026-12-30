module C = Framework_crypto
module S = Account_registration
module Pg = Framework_db.Postgres
module M = Framework_migrate.Migration
let ok = Result.get_ok
let stdenv env = (env :> Caqti_eio.stdenv)
let email address = Option.get (Account_model.Email.of_string address)
let person = email "person@example.test"
let another = email "another@example.test"

let runtime env run =
  ok (Framework_crypto_bootstrap.with_runtime ~domain_mgr:(Eio.Stdenv.domain_mgr env)
    ~workers:1 ~max_waiting:2 (fun runtime -> run runtime; Ok ()))

let with_store ?(variable="FRAMEWORK_TEST_REGISTRATION_URI") env run =
  let config = ok (Pg.Config.local_runtime ~user:"framework_account_registration"
    ~uri:(Sys.getenv variable) ()) in
  ok (Pg.with_pool ~stdenv:(stdenv env) config (fun pool -> run pool; Ok ()))

let exercise env =
  runtime env @@ fun tokens ->
  runtime env @@ fun passwords ->
  with_store env @@ fun pool ->
  let key = ok (C.Encryption.generate_key tokens S.Mail.value ~id:(ok (C.Key_id.make "registration-test"))) in
  let keys = ok (C.Encryption.keyring ~current:key ~previous:[]) in
  let password = ok (C.Password.hash passwords (ok (C.Password.input "disposable registration fixture password"))) in
  let prepare recipient =
    let token = ok (C.Token.create tokens S.Verify.value) in
    ok (C.Token.digest tokens token), ok (S.prepare ~runtime:tokens ~keys ~email:recipient token) in
  let first,draft = prepare person in
  assert (S.issue ~pool draft = Ok true);
  let second,draft = prepare person in
  assert (S.issue ~pool draft = Ok true);
  assert (S.redeem ~pool first ~password = Ok false);
  let pending = match ok (S.claim ~pool) with S.Claimed value -> value | _ -> failwith "missing mail job" in
  assert (S.email pending = person);
  let delivered = ok (S.reveal ~runtime:tokens ~keys pending) in
  assert (ok (C.Token.digest tokens (ok (C.Token.parse tokens S.Verify.value delivered))) = second);
  assert (S.claim ~pool = Ok S.Empty);
  let first,second_use = Eio.Fiber.pair
    (fun () -> S.redeem ~pool second ~password) (fun () -> S.redeem ~pool second ~password) in
  assert ((first,second_use) = (Ok true,Ok false) || (first,second_use) = (Ok false,Ok true));
  assert (S.redeem ~pool second ~password = Ok false);
  let _,duplicate = prepare person in
  assert (S.issue ~pool duplicate = Ok false);
  assert (S.claim ~pool = Ok S.Empty);
  let expired,draft = prepare another in
  assert (S.issue ~pool draft = Ok true);
  print_endline "EXPIRE_READY";
  ignore (read_line ());
  assert (S.redeem ~pool expired ~password = Ok false);
  assert (S.claim ~pool = Ok S.Empty);
  print_endline "Concurrent registration and single-use verification passed.";
  let third,draft = prepare (email "confirmed@example.test") in
  assert (S.issue ~pool draft = Ok true);
  print_endline "COMMIT_READY";
  ignore (read_line ());
  with_store ~variable:"FRAMEWORK_TEST_REGISTRATION_ACK_URI" env (fun proxy ->
    assert (S.redeem ~pool:proxy third ~password = Error Framework_db.Error.Commit_unknown));
  assert (S.redeem ~pool third ~password = Ok false);
  print_endline "Unknown acknowledgement did not produce a second enrollment."

let migrate env =
  let migration = M20261204100003_create_account_registration.migration in
  let admission = M20261204100004_add_registration_admission.migration in
  let manifest = M.manifest (M.entries Demo_data.App_migrations.manifest @ [migration;admission]) in
  let config = ok (Pg.Config.migration ~uri:(Sys.getenv "FRAMEWORK_TEST_MIGRATION_URI") ()) in
  ignore (ok (Framework_migrate.Migrator.up ~stdenv:(stdenv env) config manifest));
  print_endline "Applied registration fixture migration."

let () = Eio_main.run @@ fun env -> match Sys.argv.(1) with
  | "migrate" -> migrate env
  | "exercise" -> exercise env
  | _ -> invalid_arg "unknown registration fixture mode"
