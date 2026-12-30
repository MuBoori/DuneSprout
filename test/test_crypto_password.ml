open Framework_crypto
module Storage = Framework_crypto_persistence.Password
module Candidate = Framework_crypto_internal.Password.Candidate

let get = function Ok value -> value | Error error -> Alcotest.fail (Error.code error)

let expect_invalid = function
  | Error Error.Invalid_input -> ()
  | Error error -> Alcotest.fail (Error.code error)
  | Ok _ -> Alcotest.fail "invalid input was accepted"

let with_runtime ?workers ?max_waiting f =
  Eio_main.run @@ fun env ->
  let domain_mgr = Eio.Stdenv.domain_mgr env in
  get (Framework_crypto_bootstrap.with_runtime ~domain_mgr ?workers ?max_waiting (fun runtime ->
    Ok (f env runtime)))

let input_limits () =
  ignore (get (Password.input "\000"));
  ignore (get (Password.input (String.make 1024 'x')));
  expect_invalid (Password.input "");
  expect_invalid (Password.input (String.make 1025 'x'))

let salt = "AgICAgICAgICAgICAgICAg"
let tag = "_t2AK4axcjCEPG0_AlyB0_Ry-_naryaJf6iIRHMhZ-w"
let encode salt tag = String.concat "$" ["fw-argon2id-v1"; salt; tag]
let reference_record = encode salt tag
let candidate_record = "fw-argon2id-v2$" ^ salt ^ "$519lyhIrFzQ86KiMe8wSsonB3dNzoc0jcO6QmdPL8j4"

let malformed_records () =
  let alter_last value c = String.sub value 0 (String.length value - 1) ^ String.make 1 c in
  List.iter (fun record -> expect_invalid (Storage.record_of_string record)) [
    "";
    String.make 128 'x';
    String.make 129 'x';
    String.make 100_000 'x';
    "fw-argon2id-v3$" ^ salt ^ "$" ^ tag;
    "$argon2id$v=19$m=4294967295,t=4294967295,p=255$" ^ salt ^ "$" ^ tag;
    "fw-argon2id-v1$m=4294967295,t=4294967295,p=255$" ^ salt ^ "$" ^ tag;
    encode "" tag;
    encode (salt ^ "=") tag;
    encode salt (tag ^ "=");
    encode (alter_last salt 'h') tag;
    encode salt (alter_last tag 'x');
    encode salt ("+" ^ String.sub tag 1 (String.length tag - 1));
    encode salt ("\000" ^ String.sub tag 1 (String.length tag - 1));
    encode salt (tag ^ "$");
    encode salt (tag ^ "\n");
  ];
  let parsed = get (Storage.record_of_string reference_record) in
  Alcotest.(check string) "canonical round trip" reference_record (Storage.record_to_string parsed)

let fixed_profile () = with_runtime @@ fun _ runtime ->
  let parsed = get (Storage.record_of_string reference_record) in
  let input = get (Password.input (String.make 32 '\001')) in
  Alcotest.(check bool) "independent OpenSSL exact-profile tag" true (get (Password.verify runtime input parsed))

let reviewed_candidate () = with_runtime @@ fun _ runtime ->
  expect_invalid (Storage.record_of_string candidate_record);
  expect_invalid (Candidate.record_of_string reference_record);
  let parsed = get (Candidate.record_of_string candidate_record) in
  let input = get (Password.input (String.make 32 '\001')) in
  Alcotest.(check string) "candidate canonical round trip" candidate_record (Storage.record_to_string parsed);
  Alcotest.(check bool) "independent OpenSSL candidate vector" true (get (Password.verify runtime input parsed));
  let wrong_profile = get (Candidate.record_of_string ("fw-argon2id-v2$" ^ salt ^ "$" ^ tag)) in
  Alcotest.(check bool) "stored profile is bound to its tag" false (get (Password.verify runtime input wrong_profile));
  let legacy = get (Storage.record_of_string reference_record) in
  let input = get (Framework_crypto_internal.Password.input (String.make 32 '\001')) in
  let wrong_input = get (Framework_crypto_internal.Password.input "incorrect") in
  let dummies = get (Candidate.prepare_dummies runtime input) in
  let prepare password record = get (Candidate.verify_and_prepare runtime ~dummies ~promote:true password record) in
  Alcotest.(check bool) "dummy match cannot authenticate" true (prepare input None = Rejected);
  Alcotest.(check bool) "wrong legacy password has no upgrade" true (prepare wrong_input (Some legacy) = Rejected);
  Alcotest.(check bool) "wrong candidate password has no upgrade" true (prepare wrong_input (Some parsed) = Rejected);
  Alcotest.(check bool) "candidate already accepted" true (prepare input (Some parsed) = Accepted);
  let upgrade () = match prepare input (Some legacy) with
    | Upgrade record -> record
    | Accepted | Rejected -> Alcotest.fail "expected a candidate upgrade" in
  let first = upgrade () and second = upgrade () in
  let wire = Storage.record_to_string first in
  expect_invalid (Storage.record_of_string wire);
  Alcotest.(check bool) "successive upgrades use fresh salts" true
    (wire <> Storage.record_to_string second);
  Alcotest.(check bool) "upgraded password verifies" true
    (prepare input (Some (get (Candidate.record_of_string wire))) = Accepted)

let hash_and_verify () = with_runtime @@ fun _ runtime ->
  let input = get (Password.input "left\000right") in
  let first = get (Password.hash runtime input) in
  let second = get (Password.hash runtime input) in
  let wire_first = Storage.record_to_string first and wire_second = Storage.record_to_string second in
  let record_salt wire =
    match String.split_on_char '$' wire with
    | ["fw-argon2id-v1"; salt; tag] when String.length salt = 22 && String.length tag = 43 -> salt
    | _ -> Alcotest.fail "unexpected password record format" in
  Alcotest.(check bool) "fresh salts" true (record_salt wire_first <> record_salt wire_second);
  Alcotest.(check bool) "embedded NUL preserved" true
    (get (Password.verify runtime input (get (Storage.record_of_string wire_first))));
  Alcotest.(check bool) "truncated at NUL is wrong" false
    (get (Password.verify runtime (get (Password.input "left")) first));
  Alcotest.(check bool) "different bytes after NUL are wrong" false
    (get (Password.verify runtime (get (Password.input "left\000wrong")) second))

let expect_error expected = function
  | Error actual -> Alcotest.(check string) "error code" (Error.code expected) (Error.code actual)
  | Ok _ -> Alcotest.fail "expected an error"

let pipe_echo sw =
  let input, output = Eio_unix.pipe sw in
  let echo () =
    Eio.Flow.copy_string "io" output;
    let buffer = Cstruct.create 2 in
    Eio.Flow.read_exact input buffer;
    Alcotest.(check string) "pipe round-trip" "io" (Cstruct.to_string buffer)
  in
  echo

type guard
external create_guard : unit -> guard = "framework_crypto_guard_create"
external clear_guard : guard -> unit = "framework_crypto_guard_clear"
external arm_workspace : unit -> unit = "framework_crypto_test_password_arm" [@@noalloc]
external workspace_peak : unit -> int = "framework_crypto_test_password_peak" [@@noalloc]
external workspace_active : unit -> bool = "framework_crypto_test_password_active" [@@noalloc]
external release_workspace : unit -> unit = "framework_crypto_test_password_release" [@@noalloc]
external gated_hash : guard -> Framework_crypto_internal.Native.context -> string ->
  (string * string, int) result = "framework_crypto_test_password_hash"

let running_cancellation () = with_runtime ~workers:1 ~max_waiting:0 @@ fun env runtime ->
  let timeout f = Eio.Time.with_timeout_exn (Eio.Stdenv.clock env) 4.0 f in
  let input = get (Password.input "replacement") in
  let record = get (Storage.record_of_string reference_record) in
  let entered, enter = Eio.Promise.create () in
  Eio.Switch.run @@ fun sw ->
  Fun.protect ~finally:release_workspace @@ fun () ->
  arm_workspace ();
  let caller = Eio.Fiber.fork_promise ~sw (fun () ->
    match Eio.Cancel.sub (fun cancel ->
      Eio.Promise.resolve enter cancel;
      ignore (get (Framework_crypto_internal.Runtime.run runtime (fun () ->
        let guard = create_guard () in
        Fun.protect ~finally:(fun () -> clear_guard guard) @@ fun () ->
        let context = Framework_crypto_internal.Runtime.context runtime in
        match gated_hash guard context "cancelled password" with
        | Ok _ as ok -> ok
        | Error _ -> Error Error.Crypto_failure)))) with
    | () -> false
    | exception Eio.Cancel.Cancelled Exit -> true) in
  let cancel = timeout (fun () -> Eio.Promise.await entered) in
  timeout (fun () -> while not (workspace_active ()) do Eio.Fiber.yield () done);
  Eio.Cancel.cancel cancel Exit;
  Alcotest.(check bool) "cancelled caller returned" true
    (timeout (fun () -> Eio.Promise.await_exn caller));
  expect_error Error.Busy (Password.hash runtime input);
  expect_error Error.Busy (Password.verify runtime input record);
  expect_invalid (Password.input (String.make 1025 'x'));
  expect_invalid (Storage.record_of_string (String.make 129 'x'));
  let echo = pipe_echo sw in
  timeout echo;
  Alcotest.(check bool) "Argon2 still holds the workspace" true (workspace_active ());
  release_workspace ();
  let rec replacement () =
    match Password.hash runtime input with
    | Error Error.Busy -> Eio.Fiber.yield (); replacement ()
    | result -> get result in
  ignore (timeout replacement)

(* Hold the existing test Argon2 allocator in a real password worker, while
   its two waiting verification jobs and an independent token runtime run. *)
let account_budgets () = with_runtime ~workers:1 ~max_waiting:2 @@ fun env passwords ->
  let domain_mgr = Eio.Stdenv.domain_mgr env in
  let module Purpose = Purpose(struct let name = "framework.test.account.budget" end)() in
  let input = get (Password.input "bounded fixture") in
  let record = get (Password.hash passwords input) in
  let candidate_input = get (Framework_crypto_internal.Password.input "bounded fixture") in
  let dummies = get (Candidate.prepare_dummies passwords candidate_input) in
  let prepare () = Candidate.verify_and_prepare passwords ~dummies ~promote:true candidate_input (Some record) in
  get (Framework_crypto_bootstrap.with_runtime ~domain_mgr ~workers:1 ~max_waiting:8 (fun tokens ->
    (* Native work after release uses a separate watchdog from the checks
       that must complete while the workspace is still held. *)
    let within ~seconds phase f =
      try Eio.Time.with_timeout_exn (Eio.Stdenv.clock env) seconds f with
      | Eio.Time.Timeout -> Alcotest.failf "account budgets timed out while %s" phase in
    Eio.Switch.run @@ fun sw ->
    Fun.protect ~finally:release_workspace @@ fun () ->
    let first, second = within ~seconds:4. "checking admission and token progress with Argon2 held" (fun () ->
      arm_workspace ();
      let started, start = Eio.Promise.create () in
      let caller = Eio.Fiber.fork_promise ~sw (fun () ->
        try Eio.Cancel.sub (fun cancel ->
          Eio.Promise.resolve start cancel;
          ignore (get (Framework_crypto_internal.Runtime.run passwords (fun () ->
            let guard = create_guard () in
            Fun.protect ~finally:(fun () -> clear_guard guard) @@ fun () ->
            match gated_hash guard (Framework_crypto_internal.Runtime.context passwords) "bounded fixture" with
            | Ok _ -> Ok () | Error _ -> Error Error.Crypto_failure)))); false
        with Eio.Cancel.Cancelled Exit -> true) in
      while not (workspace_active ()) do Eio.Fiber.yield () done;
      let first = Eio.Fiber.fork_promise ~sw (fun () -> get (Password.verify passwords input record)) in
      let second = Eio.Fiber.fork_promise ~sw (fun () ->
        match get (prepare ()) with Upgrade _ -> true | Accepted | Rejected -> false) in
      expect_error Error.Busy (Password.verify passwords input record);
      expect_error Error.Busy (prepare ());
      let token_progress () =
        let token = get (Token.create tokens Purpose.value) in
        ignore (get (Token.digest tokens token));
        assert (workspace_active ()) in
      token_progress ();
      Eio.Cancel.cancel (Eio.Promise.await started) Exit;
      assert (Eio.Promise.await_exn caller);
      expect_error Error.Busy (Password.hash passwords input);
      token_progress ();
      assert (not (Eio.Promise.is_resolved first || Eio.Promise.is_resolved second));
      first, second) in
    release_workspace ();
    (* The first result follows two native operations: the cancelled hash
       still owns its worker until completion, then verification runs.
       Promotion separately verifies and derives a candidate record. *)
    let verified = within ~seconds:8. "finishing the held hash and queued verification"
      (fun () -> Eio.Promise.await_exn first) in
    let upgraded = within ~seconds:8. "finishing the queued password promotion"
      (fun () -> Eio.Promise.await_exn second) in
    Alcotest.(check bool) "queued verification succeeded" true verified;
    Alcotest.(check bool) "queued promotion produced an upgrade" true upgraded;
    within ~seconds:4. "verifying a fresh password after draining" (fun () ->
      Alcotest.(check bool) "password worker accepts new work" true
        (get (Password.verify passwords input record)));
    Ok ()))

(* Submit real, instrumented Argon2 operations from four separate owners. A
   two-slot control makes the same allocator witness overlapping workspaces. *)
let multicore_workspaces ~workers () = Eio_main.run @@ fun env ->
  let module Bootstrap = Framework_crypto_bootstrap in
  let module Runtime = Framework_crypto_internal.Runtime in
  let module Purpose = Purpose (struct let name = "framework.test.multicore" end) () in
  let domain_mgr = Eio.Stdenv.domain_mgr env in
  let passwords = get (Bootstrap.Admission.create ~workers ~max_waiting:(3 - workers)) in
  let tokens = get (Bootstrap.Admission.create ~workers:1 ~max_waiting:8) in
  let signals () = Array.init 4 (fun _ -> Eio.Promise.create ()) in
  let ready = signals () and start = signals () and submitted = signals () in
  let signal signals i = Eio.Promise.resolve (snd signals.(i)) () in
  let wait signals i = Eio.Promise.await (fst signals.(i)) in
  let hash runtime = Runtime.run runtime (fun () ->
    let guard = create_guard () in
    Fun.protect ~finally:(fun () -> clear_guard guard) @@ fun () ->
    match gated_hash guard (Runtime.context runtime) "workspace fixture" with
    | Ok _ -> Ok () | Error _ -> Error Error.Crypto_failure) in
  Eio.Time.with_timeout_exn (Eio.Stdenv.clock env) 12. @@ fun () ->
  Eio.Switch.run @@ fun sw ->
  Fun.protect ~finally:release_workspace @@ fun () ->
  let jobs = Array.init 4 (fun i ->
    let owner = Eio.Fiber.fork_promise ~sw (fun () -> Eio.Domain_manager.run domain_mgr (fun () ->
      get (Bootstrap.with_shared_runtime ~domain_mgr ~admission:passwords (fun runtime ->
        Bootstrap.with_shared_runtime ~domain_mgr ~admission:tokens (fun token_runtime ->
          signal ready i;
          wait start i;
          Eio.Switch.run @@ fun local ->
          let job = Eio.Fiber.fork_promise ~sw:local (fun () -> hash runtime) in
          let token = get (Token.create token_runtime Purpose.value) in
          ignore (get (Token.digest token_runtime token));
          signal submitted i;
          Ok (Eio.Promise.await_exn job)))))) in
    wait ready i;
    owner) in
  arm_workspace ();
  signal start 0;
  while not (workspace_active ()) do Eio.Fiber.yield () done;
  for i = 1 to 3 do signal start i done;
  for i = 0 to 3 do wait submitted i done;
  while workspace_peak () < workers do Eio.Fiber.yield () done;
  Alcotest.(check bool) "independent tokens progress with password held" true (workspace_active ());
  release_workspace ();
  let busy = Array.fold_left (fun n p -> match Eio.Promise.await_exn p with
    | Ok () -> n | Error Error.Busy -> n + 1 | Error e -> Alcotest.fail (Error.code e)) 0 jobs in
  Alcotest.(check int) "one overflow across four owners" 1 busy;
  Alcotest.(check int) "peak live 64 MiB Argon2 workspaces" workers (workspace_peak ())

let hashing_io () = with_runtime ~workers:1 ~max_waiting:0 @@ fun env runtime ->
  let clock = Eio.Stdenv.mono_clock env in
  let now () = Eio.Time.Mono.now clock in
  let milliseconds first last =
    Mtime.Span.to_float_ns (Mtime.span first last) /. 1_000_000. in
  let submitted, submit = Eio.Promise.create () in
  let input = get (Password.input (String.make 1024 'x')) in
  Eio.Switch.run @@ fun sw ->
  let echo = pipe_echo sw in
  let job = Eio.Fiber.fork_promise ~sw (fun () ->
    let start = now () in
    Eio.Promise.resolve submit ();
    let record = get (Password.hash runtime input) in
    record, milliseconds start (now ())) in
  Eio.Promise.await submitted;
  let start = now () in
  echo ();
  let io_ms = milliseconds start (now ()) in
  Alcotest.(check bool) "I/O completed while the hash was still pending" false
    (Eio.Promise.is_resolved job);
  let record, hash_ms = Eio.Promise.await_exn job in
  Alcotest.(check bool) "maximum-size password verifies" true (get (Password.verify runtime input record));
  Printf.printf "ordinary password hash %.1f ms, concurrent I/O round-trip %.3f ms\n%!" hash_ms io_ms

let () =
  Alcotest.run "password" ["password contract", [
    Alcotest.test_case "input limits" `Quick input_limits;
    Alcotest.test_case "record limits and canonical encoding" `Quick malformed_records;
    Alcotest.test_case "fixed profile vector" `Quick fixed_profile;
    Alcotest.test_case "reviewed candidate vector" `Quick reviewed_candidate;
    Alcotest.test_case "fresh salts and binary passwords" `Quick hash_and_verify;
    Alcotest.test_case "cancelled native password retains worker slot" `Quick running_cancellation;
    Alcotest.test_case "account budgets keep tokens responsive during cancelled Argon2" `Quick account_budgets;
    Alcotest.test_case "four owners share one Argon2 workspace" `Quick (multicore_workspaces ~workers:1);
    Alcotest.test_case "allocator observes two live workspaces in positive control" `Quick
      (multicore_workspaces ~workers:2);
    Alcotest.test_case "I/O during ordinary password hashing" `Quick hashing_io;
  ]]
