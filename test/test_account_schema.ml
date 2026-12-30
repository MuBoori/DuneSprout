open Framework_db

let get = function
  | Ok value -> value
  | Error error -> Alcotest.fail (Error.message error)

let email raw =
  match Account_model.Email.of_string raw with
  | Some email -> email
  | None -> Alcotest.fail "expected a valid email address"

let canonical_email () =
  let check input expected =
    Alcotest.(check string) "canonical identity" expected
      (Account_model.Email.to_string (email input))
  in
  check "First.Last_7+LABEL@Sub-Domain.EXAMPLE" "first.last_7+label@sub-domain.example";
  check "A@B.C" "a@b.c";
  let maximum = String.make 64 'a' ^ "@" ^ String.make 62 'b' ^ "." ^ String.make 61 'c' ^ ".dd" in
  let oversized = maximum ^ "d" in
  List.iter (fun (address, total, last_label) ->
    Alcotest.(check int) "ASCII byte length" total (String.length address);
    match String.split_on_char '@' address with
    | [local; domain] ->
        let labels = String.split_on_char '.' domain in
        Alcotest.(check int) "local part bytes" 64 (String.length local);
        Alcotest.(check (list int)) "domain label bytes" [62; 61; last_label] (List.map String.length labels);
        let ascii_letters = String.for_all (function 'a'..'z' -> true | _ -> false) in
        Alcotest.(check bool) "lowercase ASCII letters" true (List.for_all ascii_letters (local :: labels))
    | _ -> Alcotest.fail "boundary fixture requires one @")
    [maximum, 192, 2; oversized, 193, 3];
  check maximum maximum;
  let longest_label = "a@" ^ String.make 63 'b' ^ ".c" in
  check longest_label longest_label;
  List.iter (fun input ->
    Alcotest.(check bool) "rejected invalid ASCII identity" true
      (Account_model.Email.of_string input = None))
    ["a"; "a@b"; "a@@b.c"; "a@b."; "a@.b"; "a@b..c"; " a@b.c"; "a@b.c ";
     "a@b.c\n"; "a\000@b.c"; "é@b.c"; "a@bücher.example"; "a@b_c.com";
     ".a@b.c"; "a-@b.c"; "-a@b.c"; "a.@b.c"; "a..z@b.c"; "a/b@b.c";
     "a@-b.c"; "a@b-.c"; "a@b.c-"; "a@b.c:25";
     String.make 65 'a' ^ "@b.c"; "a@" ^ String.make 64 'b' ^ ".c"; oversized]

let with_pool env f =
  let uri = Sys.getenv "FRAMEWORK_TEST_ACCOUNT_URI" in
  let config = get (Postgres.Config.runtime ~max_connections:1 ~uri ()) in
  get (Postgres.with_pool ~stdenv:(env :> Caqti_eio.stdenv) config f)

let find pool raw = get (Account_credentials.find pool (email raw))
let snapshot pool raw =
  match find pool raw with
  | Some account -> account
  | None -> Alcotest.fail "expected a credential snapshot"

let with_access pool f =
  get (Postgres.Unit_of_work.run (Postgres.unit_of_work pool) (fun work ->
    Postgres.Work.with_access ~pool work f))

let change_fixture env sql =
  Eio.Process.run (Eio.Stdenv.process_mgr env)
    [Sys.getenv "FRAMEWORK_TEST_PSQL"; "-Xqw"; "-v"; "ON_ERROR_STOP=1";
     Sys.getenv "FRAMEWORK_TEST_MIGRATION_URI"; "-c"; sql]

let check_locked_evidence env pool first =
  let version = Account_credentials.version first in
  let compare expected =
    with_access pool (fun access ->
      Alcotest.(check bool) "locked evidence" expected
        (get (Account_credentials.matches_locked access first));
      Ok ())
  in
  let change column expression =
    change_fixture env ("UPDATE public.fw_accounts SET " ^ column ^ "=" ^ expression ^
      " WHERE id=" ^ Int64.to_string (Account_credentials.id first))
  in
  List.iter (fun (column, replacement, restore) ->
    change column replacement;
    compare false;
    if column <> "email_key" then begin
      let current = snapshot pool "first.test+label@example.test" in
      let changed = column = "generation" || column = "credential_revision" in
      Alcotest.(check bool) ("account version changes with " ^ column) changed
        (version <> Account_credentials.version current)
    end;
    change column restore;
    compare true)
    ["email_key", "upper(email_key)", "lower(email_key)";
     "verifier", "reverse(verifier)", "reverse(verifier)";
     "active", "false", "true";
     "generation", "2", "1";
     "credential_revision", "2", "1";
     "lock_slot", "1", "0"]

let checked_model () =
  let ms value = get (Db_time.of_epoch_ms value) in
  let check label expected actual = Alcotest.(check bool) label expected actual in
  check "well-formed digest" true (Account_model.valid_digest (String.make 43 'A'));
  check "incorrect digest width" false (Account_model.valid_digest (String.make 42 'A'));
  check "noncanonical tail bits" false (Account_model.valid_digest (String.make 42 'A' ^ "B"));
  check "incorrect digest alphabet" false (Account_model.valid_digest ("!" ^ String.make 42 'A'));
  check "counter overflow" true (Account_model.successor Int64.max_int = Error Error.Invalid_data);
  check "negative counter" true (Account_model.successor (-1L) = Error Error.Invalid_data);
  check "increment" true (Account_model.successor 1L = Ok 2L);
  check "anonymous zero generation" true (Account_model.valid_session_generation ~account_id:None ~generation:0L);
  check "anonymous positive generation" false (Account_model.valid_session_generation ~account_id:None ~generation:1L);
  check "bound zero generation" false (Account_model.valid_session_generation ~account_id:(Some 1L) ~generation:0L);
  check "bound positive generation" true (Account_model.valid_session_generation ~account_id:(Some 1L) ~generation:1L);
  check "ordered times" true (Account_model.valid_session_times ~opened:(ms 0L) ~observed:(ms 1L)
    ~idle_end:(ms 2L) ~absolute_end:(ms 2L));
  check "outside absolute limit" false (Account_model.valid_session_times ~opened:(ms 0L) ~observed:(ms 1L)
    ~idle_end:(ms 3L) ~absolute_end:(ms 2L))

let credential_read password () = Eio_main.run @@ fun env ->
  let first, second = with_pool env (fun pool ->
    let first = snapshot pool "FiRsT.TEST+LABEL@Example.TEST" in
    let second = snapshot pool "Second@Test.Example" in
    let first_id = Account_credentials.id first in
    Alcotest.(check bool) "generated distinct positive IDs" true
      (first_id > 0L && Account_credentials.id second > first_id);
    Alcotest.(check bool) "different owners have distinct versions" true
      (Account_credentials.version first <> Account_credentials.version second);
    Alcotest.(check bool) "unknown account" true (find pool "unknown@test.example" = None);
    Alcotest.(check bool) "inactive requires dummy" true
      (Account_credentials.eligible_record (snapshot pool "disabled@test.example") = None);
    Alcotest.(check bool) "malformed verifier requires dummy" true
      (Account_credentials.eligible_record (snapshot pool "bad@test.example") = None);
    Alcotest.(check bool) "invalid generation requires dummy" true
      (Account_credentials.eligible_record (snapshot pool "generation@test.example") = None);
    Alcotest.(check bool) "invalid credential revision requires dummy" true
      (Account_credentials.eligible_record (snapshot pool "revision@test.example") = None);
    let inactive_id = Account_credentials.id (snapshot pool "disabled@test.example") in
    let invalid_generation_id = Account_credentials.id (snapshot pool "generation@test.example") in
    let invalid_revision_id = Account_credentials.id (snapshot pool "revision@test.example") in
    with_access pool (fun access ->
      let same = get (Account_credentials.matches_locked access first) in
      Alcotest.(check bool) "runtime locks its snapshot" true same;
      let generation = get (Account_credentials.active_generation access ~id:first_id) in
      Alcotest.(check (option int64)) "active generation" (Some 1L) generation;
      Alcotest.(check (option int64)) "inactive generation" None
        (get (Account_credentials.active_generation access ~id:inactive_id));
      List.iter (fun id ->
        Alcotest.(check (option int64)) "invalid counters close active generation" None
          (get (Account_credentials.active_generation access ~id)))
        [invalid_generation_id; invalid_revision_id];
      Ok ());
    check_locked_evidence env pool first;
    let check_unavailable () =
      change_fixture env "REVOKE SELECT ON public.fw_accounts FROM framework_account";
      Fun.protect
        ~finally:(fun () -> change_fixture env "GRANT SELECT ON public.fw_accounts TO framework_account")
        (fun () ->
          match Account_credentials.find pool (email "first.test+label@example.test") with
          | Error Error.Database -> ()
          | _ -> Alcotest.fail "credential read should fail closed when SELECT is denied")
    in
    check_unavailable ();
    Ok (first, second))
  in
  let verify_runtime runtime =
    let crypto = function Ok value -> value | Error _ -> Alcotest.fail "password operation failed" in
    let verifier account =
      match Account_credentials.eligible_record account with
      | Some record -> record
      | None -> Alcotest.fail "expected eligible password record"
    in
    let input = crypto (Framework_crypto.Password.input password) in
    Alcotest.(check bool) "real configured verifier" true
      (crypto (Framework_crypto.Password.verify runtime input (verifier first)));
    Alcotest.(check bool) "different credential does not match" false
      (crypto (Framework_crypto.Password.verify runtime input (verifier second)));
    Ok ()
  in
  match Framework_crypto_bootstrap.with_runtime ~domain_mgr:(Eio.Stdenv.domain_mgr env)
          ~workers:1 ~max_waiting:2 verify_runtime with
  | Ok () -> ()
  | Error _ -> Alcotest.fail "password provider unavailable"

let () =
  let password = In_channel.input_all stdin in
  Alcotest.run "account credential repository" [
    "identity", [Alcotest.test_case "canonical grammar and bounds" `Quick canonical_email;
                 Alcotest.test_case "checked digest, counter and time invariants" `Quick checked_model];
    "repository", [Alcotest.test_case "snapshot, eligibility, lock and real verifier" `Quick
                       (credential_read password)];
  ]
