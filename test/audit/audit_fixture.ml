(* Owned-cluster fixture for the audit store. Prints fixed status lines only.
   The signing seed is generated per run by the test and read from a 0600
   file; it is never printed. *)
module Pg = Framework_db.Postgres
module M = Framework_migrate.Migration
module A = Framework_audit
module S = Framework_audit_postgres
module G = Framework_grant
module C = Framework_crypto

let ok = function Ok v -> v | Error e -> failwith (Framework_db.Error.code e)
let crypto = function Ok v -> v | Error e -> failwith (C.Error.code e)
let get = function Some v -> v | None -> failwith "invalid fixture value"
let migrated = function Ok v -> v | Error e -> failwith (Framework_migrate.Migrator.code e)
let stdenv env = (env :> Caqti_eio.stdenv)

let framework = M20261207010000_create_operator_audit.migration
let tables () = M.manifest (M.entries Demo_data.App_migrations.manifest @ [framework])
let v1 () = M.manifest (M.entries (tables ()) @ [M20261207010001_provision_fixture_audit.migration;
                                                 M20261207111020_add_audit_key_pin.migration])
let seeded () = M.manifest (M.entries (v1 ()) @ [M20261208120000_add_operator_grants.migration])
let migration_config () = ok (Pg.Config.migration ~uri:(Sys.getenv "FRAMEWORK_TEST_MIGRATION_URI") ())

(* One connection and no waiting room: a second checkout while one is held
   fails with Busy immediately. *)
let with_pool env setting f =
  let config = ok (Pg.Config.runtime ~max_connections:1 ~max_waiting:0 ~checkout_timeout:5.0
                     ~statement_timeout_ms:5000 ~lock_timeout_ms:4000 ~uri:(Sys.getenv setting) ()) in
  ok (Pg.with_pool ~stdenv:(stdenv env) config f)

let probe pool = match Pg.use pool (fun _ -> Ok ()) with
  | Ok () -> `Free | Error Framework_db.Error.Busy -> `Held | Error _ -> `Other

let seed name =
  let bytes = In_channel.with_open_bin (Sys.getenv name) In_channel.input_all in
  if String.length bytes <> 32 then failwith "fixture seed size";
  Bytes.of_string bytes

let keys ?(setting = "AUDIT_TEST_SEED") runtime =
  crypto (Framework_crypto_bootstrap.Provisioning.signing_private_key_of_seed runtime A.purpose
            ~id:(crypto (C.Key_id.make "audit-test")) (seed setting))

(* A signer pinned to the public key derived from the seed. *)
let pinned ?setting ?before_sign runtime =
  let private_key, public_key = keys ?setting runtime in
  crypto (A.pinned_signer ?before_sign runtime private_key public_key)

let installation = "00112233445566778899aabbccddeeff"
let trace = get (Framework_core.Trace_id.Adapter.of_storage installation)

(* The operator public key derived from a seed, under the grant purpose. *)
let operator_pin ?(setting = "AUDIT_OPERATOR_SEED") runtime =
  let private_key, public_key = crypto (Framework_crypto_bootstrap.Provisioning.signing_private_key_of_seed
    runtime G.purpose ~id:(crypto (C.Key_id.make G.key_id_text)) (seed setting)) in
  C.Signing.destroy_private_key private_key;
  crypto (G.key_pin runtime public_key)

let now_ms env = Int64.of_float (Eio.Time.now (Eio.Stdenv.clock env) *. 1000.)
let print_append = function
  | Ok (r : S.receipt) -> Printf.printf "ok %Ld\n%!" r.position
  | Error e -> Printf.printf "error:%s\n%!" (S.error_code e)
let draft ?(operation = "migrate") index =
  let event = if index mod 2 = 0 then A.Intent
    else A.Outcome {outcome = A.Failed (get (A.code "audit_unavailable")); exit_status = 4} in
  get (A.draft ~application:(get (A.application "framework-demo")) ~version:(get (A.version "0.1.0~dev"))
         ~operation:(get (A.operation operation)) ~effect_kind:A.Database_write
         ~environment:A.Production ~event ~trace)

(* A draft with its own trace and phase (an outcome succeeds with 0). *)
let traced_draft phase trace_text =
  let event = if phase = "intent" then A.Intent else A.Outcome {outcome = A.Succeeded; exit_status = 0} in
  get (A.draft ~application:(get (A.application "framework-demo")) ~version:(get (A.version "0.1.0~dev"))
         ~operation:(get (A.operation "migrate")) ~effect_kind:A.Database_write ~environment:A.Production ~event
         ~trace:(get (Framework_core.Trace_id.Adapter.of_storage trace_text)))

(* A granted intent's draft: its trace is the grant nonce, so each granted
   invocation has its own trace, as each real invocation does. *)
let granted_draft grant = traced_draft "intent" grant

let install_draft =
  get (A.draft ~application:(get (A.application "framework-demo")) ~version:(get (A.version "0.1.0~dev"))
         ~operation:(get (A.operation "audit:install")) ~effect_kind:A.Database_write
         ~environment:A.Production ~event:(A.Outcome {outcome = A.Succeeded; exit_status = 0}) ~trace)

(* The installing transaction's outcome as a database error. *)
let sealed = function
  | Ok () -> Ok ()
  | Error (S.Database e) -> Error e
  | Error (S.Outside_window | S.Excess_privilege) -> Error Framework_db.Error.Rollback_only

(* A grant use from the fixture's window, relative to the local clock, the
   installation it names ([-] for bootstrap) and the own or other operator
   seed's pin. *)
let bounds env runtime ~uses ~start ~end_ ~named ~operator =
  let now = now_ms env in
  S.{uses = int_of_string uses; not_before_ms = Int64.add now (Int64.of_string start);
     expires_ms = Int64.add now (Int64.of_string end_);
     operator_pin = operator_pin ~setting:(if operator = "other" then "AUDIT_OTHER_OPERATOR_SEED"
                                           else "AUDIT_OPERATOR_SEED") runtime;
     installation = (if named = "-" then None else Some named)}

let operator_reference grant = get (A.grant_ref ~grant ~key_id:(crypto (C.Key_id.make G.key_id_text)))

let with_runtime env f =
  crypto (Framework_crypto_bootstrap.with_runtime ~domain_mgr:(Eio.Stdenv.domain_mgr env)
            (fun runtime -> Ok (f runtime)))

let verify_line = function
  | Ok (v : S.verification) -> Printf.sprintf "verified %Ld head %Ld" v.verified v.head.position
  | Error (S.Store e) -> "store " ^ S.error_code e
  | Error (S.Chain (A.Invalid {position; reason})) ->
      Printf.sprintf "invalid %Ld %s" position (A.reason_code reason)
  | Error (S.Chain (A.Crypto e)) -> "crypto " ^ C.Error.code e
  | Error (S.Truncated {head; expected}) -> Printf.sprintf "truncated %Ld %Ld" head expected
  | Error S.Install_missing -> "install_missing"
  | Error S.Installation_mismatch -> "installation_mismatch"
  | Error S.Grant_use_mismatch -> "grant_use_mismatch"

(* The v1 installation entry a binary before add_operator_grants appended,
   signed with the operator's audit seed (FRAMEWORK_AUDIT_KEY_FILE,
   framework-audit-1), for [application] and [version]. *)
let forge_v1_install env ~application ~version trace_text time_ms =
  with_runtime env (fun runtime ->
    let private_key, public_key = crypto (Framework_crypto_bootstrap.Provisioning.signing_private_key_of_seed
      runtime A.purpose ~id:(crypto (C.Key_id.make "framework-audit-1")) (seed "FRAMEWORK_AUDIT_KEY_FILE")) in
    let signer = crypto (A.pinned_signer runtime private_key public_key) in
    let draft = get (A.draft ~application:(get (A.application application))
      ~version:(get (A.version version)) ~operation:(get (A.operation "audit:install"))
      ~effect_kind:A.Database_write ~environment:A.Production
      ~event:(A.Outcome {outcome = A.Succeeded; exit_status = 0})
      ~trace:(get (Framework_core.Trace_id.Adapter.of_storage trace_text))) in
    let unsigned = get (A.unsigned ~position:1L ~time_ms:(Int64.of_string time_ms)
      ~login:"framework_audit_writer" ~key_id:(A.signer_key_id signer) ~previous:None draft) in
    let s = crypto (A.sign signer unsigned) in
    Printf.printf "%s|%Ld|%s|%s|%s|%s|%s|%s\n" (Option.get (A.signer_pin signer)) s.time_ms s.operation
      s.effect_kind s.environment s.phase s.key_id s.signature)

let () = Eio_main.run @@ fun env -> match List.tl (Array.to_list Sys.argv) with
  | ["migrate"; which] ->
      let manifest = match which with
        | "tables" -> tables () | "v1" -> v1 () | "seeded" -> seeded () | _ -> invalid_arg which in
      ignore (migrated (Framework_migrate.Migrator.up ~stdenv:(stdenv env) (migration_config ()) manifest));
      print_endline "migrated"
  | ["cycle"] ->
      (* Down, reapply and a stable checksum, before the head is provisioned. *)
      let checksum () =
        let rows = migrated (Framework_migrate.Migrator.status ~stdenv:(stdenv env) (migration_config ()) (tables ())) in
        match List.find_opt (fun (s : Framework_migrate.Migrator.status) -> s.version = M.version framework) rows with
        | Some {checksum; state = Applied _; _} -> checksum
        | Some _ | None -> "not-applied" in
      let before = checksum () in
      assert (before = M.checksum framework);
      ignore (migrated (Framework_migrate.Migrator.rollback ~steps:1 ~stdenv:(stdenv env) (migration_config ()) (tables ())));
      let down = checksum () in
      ignore (migrated (Framework_migrate.Migrator.up ~stdenv:(stdenv env) (migration_config ()) (tables ())));
      Printf.printf "cycled %s %s\n" down (if checksum () = before then "stable" else "changed")
  | ["bindings"] ->
      let read name = Sys.getenv_opt name in
      let resolve binding = match Framework_db.Connection_binding.resolve ~read binding with
        | Ok config -> config | Error _ -> failwith "binding" in
      Printf.printf "bindings %s %b %s %b\n"
        (Framework_db.Connection_binding.name S.writer_binding)
        (Pg.Config.uses_login ~user:"framework_audit_writer" (resolve S.writer_binding))
        (Framework_db.Connection_binding.name S.reader_binding)
        (Pg.Config.uses_login ~user:"framework_audit_reader" (resolve S.reader_binding))
  | ["append"; count; setting] ->
      (* Each append reports its outcome; Busy is retried here because it is a
         definite non-commit. Every signature runs with a checkout probe. *)
      with_runtime env (fun runtime ->
        with_pool env setting (fun pool ->
          let probes = ref 0 and held = ref 0 and busy = ref 0 in
          let signer = pinned runtime ~before_sign:(fun () ->
            incr probes; if probe pool <> `Free then incr held) in
          let writer = S.writer pool in
          let rec append index =
            match S.append writer signer (draft index) with
            | Error S.Busy -> incr busy; append index
            | Ok r -> Printf.printf "ok %Ld\n%!" r.position
            | Error e -> Printf.printf "error:%s\n%!" (S.error_code e) in
          for index = 1 to int_of_string count do append index done;
          Printf.printf "probes %d held %d busy %d\n" !probes !held !busy;
          Ok ()))
  | ["install"] ->
      (* The installation entry: operation audit:install, outcome succeeded,
         exit 0. The store accepts it only at position 0. *)
      with_runtime env (fun runtime ->
        with_pool env "FRAMEWORK_AUDIT_WRITER_DATABASE_URL" (fun pool ->
          (match S.append (S.writer pool) (pinned runtime) install_draft with
           | Ok r -> Printf.printf "ok %Ld\n" r.position
           | Error e -> Printf.printf "error:%s\n" (S.error_code e));
          Ok ()))
  | ["forge-first"; time_ms] ->
      (* A correctly signed position 1 that is not the installation entry, as
         a store written before the installation entry was mandatory. The
         test inserts it as the table owner. Fixed columns only. *)
      with_runtime env (fun runtime ->
        let signer = pinned runtime in
        let unsigned = get (A.unsigned ~position:1L ~time_ms:(Int64.of_string time_ms)
          ~login:"framework_audit_writer" ~key_id:(A.signer_key_id signer) ~previous:None (draft 0)) in
        let s = crypto (A.sign signer unsigned) in
        Printf.printf "%Ld|%s|%s|%s|%s|%s|%s|%s|%s|%s\n" s.time_ms s.application s.version s.operation
          s.effect_kind s.environment s.phase s.trace s.key_id s.signature)
  | ["append-operation"; operation] ->
      with_runtime env (fun runtime ->
        with_pool env "FRAMEWORK_AUDIT_WRITER_DATABASE_URL" (fun pool ->
          (match S.append (S.writer pool) (pinned runtime) (draft ~operation 0) with
           | Ok r -> Printf.printf "ok %Ld\n" r.position
           | Error e -> Printf.printf "error:%s\n" (S.error_code e));
          Ok ()))
  | ["seal"] ->
      (* The installing transaction's grants and key pin, on the fixture's
         migration-ledger installation. *)
      with_runtime env (fun runtime ->
        let pin = Option.get (A.signer_pin (pinned runtime)) in
        let operator_pin = operator_pin runtime in
        ok (Pg.with_connection ~stdenv:(stdenv env) (migration_config ()) (fun session ->
          Pg.transaction session (fun () ->
            sealed (S.seal ~pin ~operator_pin ~installation ~environment:A.Production session))));
        print_endline "sealed")
  | ["checksums"] ->
      List.iter (fun m -> Printf.printf "%s %s\n" (M.version m) (M.checksum m)) (M.entries (seeded ()))
  | ["pins"] ->
      with_runtime env (fun runtime ->
        Printf.printf "pins %s %s\n" (Option.get (A.signer_pin (pinned runtime))) (operator_pin runtime))
  | ["append-granted"; grant; uses; start; end_; named; operator] ->
      (* A granted intent: the grant's nonce, its uses, its window relative to
         the local clock and the installation it names ([-] for bootstrap),
         consumed with the operator pin of the own or the other seed. *)
      with_runtime env (fun runtime ->
        let consume = bounds env runtime ~uses ~start ~end_ ~named ~operator in
        with_pool env "FRAMEWORK_AUDIT_WRITER_DATABASE_URL" (fun pool ->
          (* Busy is a definite non-commit (three head conflicts), retried
             here as in [append]. *)
          let rec append () = match S.append ~use:(S.Consume consume) (S.writer pool) (pinned runtime)
                                      (A.granted (operator_reference grant) (granted_draft grant)) with
            | Error S.Busy -> append ()
            | result -> print_append result in
          append ();
          Ok ()))
  | ["append-trace"; phase; trace_text] ->
      (* An ungranted draft with its own trace and phase. *)
      with_runtime env (fun runtime ->
        with_pool env "FRAMEWORK_AUDIT_WRITER_DATABASE_URL" (fun pool ->
          let rec append () = match S.append (S.writer pool) (pinned runtime) (traced_draft phase trace_text) with
            | Error S.Busy -> append ()
            | result -> print_append result in
          append ();
          Ok ()))
  | ["forge-v2-after"; phase; grant; trace_text] ->
      (* A correctly signed v2 entry after the current head with this phase,
         grant ([-] for none) and trace, which the test inserts as the table
         owner. Fixed columns only. *)
      with_runtime env (fun runtime ->
        with_pool env "FRAMEWORK_AUDIT_READER_DATABASE_URL" (fun pool ->
          let rec last after = match S.read (S.reader pool) ~after with
            | Ok {entries = []; head; _} -> head
            | Ok {entries; head; _} when List.length entries < S.max_page -> ignore entries; head
            | Ok {entries; _} -> last (List.nth entries (List.length entries - 1)).A.position
            | Error e -> failwith (S.error_code e) in
          let head = last 0L in
          let previous = Option.map (fun text ->
            get (Result.to_option (Base64.decode ~pad:false ~alphabet:Base64.uri_safe_alphabet text)))
            head.last_signature in
          let signer = pinned runtime in
          let time_ms = Int64.max (now_ms env) (Int64.succ head.last_time_ms) in
          let d = traced_draft phase trace_text in
          let d = if grant = "-" then d else A.granted (operator_reference grant) d in
          let unsigned = get (A.unsigned_v2 ~position:(Int64.succ head.position) ~time_ms
            ~login:"framework_audit_writer" ~key_id:(A.signer_key_id signer) ~previous d) in
          let s = crypto (A.sign signer unsigned) in
          let text = function Some v -> v | None -> "" in
          Printf.printf "%Ld|%Ld|%s|%s|%s|%s|%s|%s|%s|%s|%s|%s|%s|%s|%s\n" s.position s.time_ms s.application
            s.version s.operation s.effect_kind s.environment s.phase (text s.outcome)
            (match s.exit_status with Some v -> Int64.to_string v | None -> "") s.trace s.key_id
            (text s.grant) (text s.grant_key) s.signature;
          Ok ()))
  | ["append-grant"; mode; grant; uses; start; end_; named; operator; trace_text; phase] ->
      (* A granted draft with its own trace and phase: [consume] records a
         use, [carry] records none and needs this trace's intent use. *)
      with_runtime env (fun runtime ->
        let bounds = bounds env runtime ~uses ~start ~end_ ~named ~operator in
        let use = match mode with "carry" -> S.Carry bounds | _ -> S.Consume bounds in
        let event = if phase = "intent" then A.Intent else A.Outcome {outcome = A.Succeeded; exit_status = 0} in
        let d = get (A.draft ~application:(get (A.application "framework-demo"))
                       ~version:(get (A.version "0.1.0~dev")) ~operation:(get (A.operation "migrate"))
                       ~effect_kind:A.Database_write ~environment:A.Production ~event
                       ~trace:(get (Framework_core.Trace_id.Adapter.of_storage trace_text))) in
        with_pool env "FRAMEWORK_AUDIT_WRITER_DATABASE_URL" (fun pool ->
          let rec append () = match S.append ~use (S.writer pool) (pinned runtime)
                                      (A.granted (operator_reference grant) d) with
            | Error S.Busy -> append ()
            | result -> print_append result in
          append ();
          Ok ()))
  | ["append-granted-paused"; grant; ready; go] ->
      (* A single-use granted intent that pauses after its short read, at its
         first signature, until [go] exists. Prints its result and how many
         times it signed. *)
      with_runtime env (fun runtime ->
        let consume = bounds env runtime ~uses:"1" ~start:"-60000" ~end_:"600000" ~named:installation
            ~operator:"own" in
        let signs = ref 0 in
        let before_sign () =
          incr signs;
          if !signs = 1 then begin
            Out_channel.with_open_bin ready ignore;
            let rec wait n =
              if not (Sys.file_exists go) then
                if n = 0 then failwith "fixture pause timed out" else (Unix.sleepf 0.02; wait (n - 1)) in
            wait 3000
          end in
        with_pool env "FRAMEWORK_AUDIT_WRITER_DATABASE_URL" (fun pool ->
          let result = S.append ~use:(S.Consume consume) (S.writer pool) (pinned ~before_sign runtime)
              (A.granted (operator_reference grant) (granted_draft grant)) in
          (match result with
           | Ok (r : S.receipt) -> Printf.printf "ok %Ld signs %d\n%!" r.position !signs
           | Error e -> Printf.printf "error:%s signs %d\n%!" (S.error_code e) !signs);
          Ok ()))
  | "issue-shifted-read" :: path :: grant :: operation :: named :: shift :: arguments ->
      (* A single-use read grant for framework-demo 0.1.0-dev, valid from
         [shift] milliseconds after the local clock for ten minutes. *)
      with_runtime env (fun runtime ->
        let id = crypto (C.Key_id.make G.key_id_text) in
        let private_key, public_key = crypto (Framework_crypto_bootstrap.Provisioning.signing_private_key_of_seed
          runtime G.purpose ~id (seed "FRAMEWORK_OPERATOR_KEY_FILE")) in
        let not_before_ms = Int64.add (now_ms env) (Int64.of_string shift) in
        let unsigned = match G.unsigned ~unattended:false ~issuer:id ~grant
            ~application:(get (A.application "framework-demo")) ~version:(get (A.version "0.1.0-dev"))
            ~operation:(get (A.operation operation)) ~grant_class:G.Read ~installation:(Some named)
            ~not_before_ms ~expires_ms:(Int64.add not_before_ms 600_000L) ~uses:1 ~arguments with
          | Ok u -> u | Error e -> failwith (G.error_code e) in
        let signed = crypto (Framework_grant_issuer.sign runtime private_key public_key unsigned) in
        Out_channel.with_open_gen [Open_wronly; Open_creat; Open_excl; Open_binary] 0o600 path (fun channel ->
          Out_channel.output_string channel (G.encode signed));
        print_endline "issued")
  | "issue-shifted" :: path :: grant :: operation :: named :: shift :: arguments ->
      (* A single-use migration grant for framework-demo 0.1.0-dev signed with
         the operator seed at FRAMEWORK_OPERATOR_KEY_FILE, valid from [shift]
         milliseconds after the local clock for ten minutes; written
         exclusively with mode 0600. *)
      with_runtime env (fun runtime ->
        let id = crypto (C.Key_id.make G.key_id_text) in
        let private_key, public_key = crypto (Framework_crypto_bootstrap.Provisioning.signing_private_key_of_seed
          runtime G.purpose ~id (seed "FRAMEWORK_OPERATOR_KEY_FILE")) in
        let not_before_ms = Int64.add (now_ms env) (Int64.of_string shift) in
        let unsigned = match G.unsigned ~unattended:false ~issuer:id ~grant
            ~application:(get (A.application "framework-demo")) ~version:(get (A.version "0.1.0-dev"))
            ~operation:(get (A.operation operation)) ~grant_class:G.Migration
            ~installation:(if named = "-" then None else Some named) ~not_before_ms
            ~expires_ms:(Int64.add not_before_ms 600_000L) ~uses:1 ~arguments with
          | Ok u -> u | Error e -> failwith (G.error_code e) in
        let signed = crypto (Framework_grant_issuer.sign runtime private_key public_key unsigned) in
        Out_channel.with_open_gen [Open_wronly; Open_creat; Open_excl; Open_binary] 0o600 path (fun channel ->
          Out_channel.output_string channel (G.encode signed));
        print_endline "issued")
  | ["append-env"; environment] ->
      let environment = match environment with
        | "development" -> A.Development | "test" -> A.Test | _ -> A.Production in
      with_runtime env (fun runtime ->
        let d = get (A.draft ~application:(get (A.application "framework-demo"))
                       ~version:(get (A.version "0.1.0~dev")) ~operation:(get (A.operation "migrate"))
                       ~effect_kind:A.Database_write ~environment ~event:A.Intent ~trace) in
        with_pool env "FRAMEWORK_AUDIT_WRITER_DATABASE_URL" (fun pool ->
          print_append (S.append (S.writer pool) (pinned runtime) d);
          Ok ()))
  | ["forge-v1-after"] ->
      (* A correctly signed v1 entry after the current head, which the test
         inserts as the table owner. Fixed columns only. *)
      with_runtime env (fun runtime ->
        with_pool env "FRAMEWORK_AUDIT_READER_DATABASE_URL" (fun pool ->
          let rec last after = match S.read (S.reader pool) ~after with
            | Ok {entries = []; head; _} -> head
            | Ok {entries; head; _} when List.length entries < S.max_page -> ignore entries; head
            | Ok {entries; _} -> last (List.nth entries (List.length entries - 1)).A.position
            | Error e -> failwith (S.error_code e) in
          let head = last 0L in
          let previous = Option.map (fun text ->
            get (Result.to_option (Base64.decode ~pad:false ~alphabet:Base64.uri_safe_alphabet text)))
            head.last_signature in
          let signer = pinned runtime in
          let time_ms = Int64.max (now_ms env) (Int64.succ head.last_time_ms) in
          let unsigned = get (A.unsigned ~position:(Int64.succ head.position) ~time_ms
            ~login:"framework_audit_writer" ~key_id:(A.signer_key_id signer) ~previous (draft 0)) in
          let s = crypto (A.sign signer unsigned) in
          Printf.printf "%Ld|%Ld|%s|%s|%s|%s|%s|%s|%s|%s|%s\n" s.position s.time_ms s.application s.version
            s.operation s.effect_kind s.environment s.phase s.trace s.key_id s.signature;
          Ok ()))
  | "v1-store" :: rest ->
      (* A store installed by a binary before add_operator_grants: the first
         three (or the given number of) audit-store migrations of the demo
         under the audit ledger. *)
      let applied = match rest with [n] -> int_of_string n | _ -> 3 in
      let manifest = M.manifest (List.filteri (fun index _ -> index < applied)
        (M.entries Demo_data.App_migrations.operator_audit)) in
      let config = ok (Pg.Config.migration ~uri:(Sys.getenv "FRAMEWORK_MIGRATION_DATABASE_URL") ()) in
      ignore (migrated (Framework_migrate.Migrator.Audit_store.install ~stdenv:(stdenv env) config manifest
        ~pins:(Framework_migrate.Migrator.Audit_store.pins manifest) ~absent:S.absent ~finish:(fun _ -> Ok ())));
      print_endline "v1 store"
  | ["v1-generated-store"] ->
      (* The same for a generated starter or framework-scheduler, whose
         pinned store provisions through m20261207020001: its first three
         migrations under the audit ledger. *)
      let manifest = M.manifest [M20261207010000_create_operator_audit.migration;
                                 M20261207020001_provision_operator_audit.migration;
                                 M20261207111020_add_audit_key_pin.migration] in
      let config = ok (Pg.Config.migration ~uri:(Sys.getenv "FRAMEWORK_MIGRATION_DATABASE_URL") ()) in
      ignore (migrated (Framework_migrate.Migrator.Audit_store.install ~stdenv:(stdenv env) config manifest
        ~pins:(Framework_migrate.Migrator.Audit_store.pins manifest) ~absent:S.absent ~finish:(fun _ -> Ok ())));
      print_endline "v1 store"
  | ["forge-v1-install"; trace_text; time_ms] ->
      forge_v1_install env ~application:"framework-demo" ~version:"0.1.0-dev" trace_text time_ms
  | ["forge-v1-install"; trace_text; time_ms; application; version] ->
      forge_v1_install env ~application ~version trace_text time_ms
  | ["seal-again"] ->
      (* A second pin on the same head is refused. *)
      with_runtime env (fun runtime ->
        let pin = Option.get (A.signer_pin (pinned ~setting:"AUDIT_OTHER_SEED" runtime)) in
        match Pg.with_connection ~stdenv:(stdenv env) (migration_config ()) (fun session ->
            Pg.transaction session (fun () ->
              sealed (S.seal ~pin ~operator_pin:(operator_pin runtime) ~installation ~environment:A.Production
                        session))) with
        | Ok () -> print_endline "resealed"
        | Error e -> print_endline ("error:" ^ Framework_db.Error.code e))
  | ["append-unpinned"] | ["append-other"] as mode ->
      (* An unpinned signer, or one whose seed differs from the pinned key. *)
      with_runtime env (fun runtime ->
        let signer = match mode with
          | ["append-other"] -> pinned ~setting:"AUDIT_OTHER_SEED" runtime
          | _ -> A.signer runtime (fst (keys runtime)) in
        with_pool env "FRAMEWORK_AUDIT_WRITER_DATABASE_URL" (fun pool ->
          (match S.append (S.writer pool) signer (draft 0) with
           | Ok r -> Printf.printf "ok %Ld\n" r.position
           | Error e -> Printf.printf "error:%s\n" (S.error_code e));
          Ok ()))
  | ["probe-control"] ->
      (* The probe detects a held checkout. *)
      with_pool env "FRAMEWORK_AUDIT_WRITER_DATABASE_URL" (fun pool ->
        let inside = ok (Pg.use pool (fun _ -> Ok (probe pool))) in
        Printf.printf "control %s %s\n" (if inside = `Held then "held" else "missed")
          (if probe pool = `Free then "free" else "busy");
        Ok ())
  | "verify" :: rest ->
      let expect_head = match rest with [] -> None | [n] -> Some (Int64.of_string n) | _ -> invalid_arg "verify" in
      with_runtime env (fun runtime ->
        let _, public_key = keys runtime in
        with_pool env "FRAMEWORK_AUDIT_READER_DATABASE_URL" (fun pool ->
          let probes = ref 0 and held = ref 0 in
          let line = verify_line (S.verify ?expect_head
            ~before_verify:(fun () -> incr probes; if probe pool <> `Free then incr held)
            (S.reader pool) runtime public_key) in
          Printf.printf "%s probes %d held %d\n" line !probes !held;
          Ok ()))
  | ["read"; after] ->
      with_pool env "FRAMEWORK_AUDIT_READER_DATABASE_URL" (fun pool ->
        (match S.read (S.reader pool) ~after:(Int64.of_string after) with
         | Ok {head; entries; _} ->
             let positions = List.map (fun (e : A.stored) -> e.position) entries in
             let first, last = match positions with
               | [] -> 0L, 0L | p :: _ -> p, List.nth positions (List.length positions - 1) in
             Printf.printf "page %d %Ld %Ld head %Ld\n" (List.length entries) first last head.position
         | Error e -> Printf.printf "error:%s\n" (S.error_code e));
        Ok ())
  | ["sentinel"] ->
      (* Secret-shaped values from the environment cannot become fields. *)
      let refused = List.for_all (fun name ->
        let value = Sys.getenv name in
        A.operation value = None && A.application value = None && A.code value = None)
        ["AUDIT_SENTINEL_URL"; "AUDIT_SENTINEL_PASSWORD"] in
      Printf.printf "sentinel refused %b\n" refused
  | ["vector"] ->
      (* Generator for the frozen v1 vector file. The seed is the documented
         non-secret test vector 0x00..0x1f. *)
      with_runtime env (fun runtime ->
        let id = crypto (C.Key_id.make "audit-v1-vector") in
        let private_key, public_key = crypto (Framework_crypto_bootstrap.Provisioning.signing_private_key_of_seed
          runtime A.purpose ~id (Bytes.init 32 Char.chr)) in
        let signer = A.signer runtime private_key in
        let base ~event = get (A.draft ~application:(get (A.application "framework-demo"))
          ~version:(get (A.version "0.1.0~dev")) ~operation:(get (A.operation "migrate"))
          ~effect_kind:A.Database_write ~environment:A.Production ~event
          ~trace:(get (Framework_core.Trace_id.Adapter.of_storage "0123456789abcdef0123456789abcdef"))) in
        let first = get (A.unsigned ~position:1L ~time_ms:1733529600000L ~login:"framework_audit_writer"
          ~key_id:id ~previous:None (base ~event:A.Intent)) in
        let s1 = crypto (A.sign signer first) in
        let raw = get (Result.to_option (Base64.decode ~pad:false ~alphabet:Base64.uri_safe_alphabet s1.signature)) in
        let second = get (A.unsigned ~position:2L ~time_ms:1733529600123L ~login:"framework_audit_writer"
          ~key_id:id ~previous:(Some raw)
          (base ~event:(A.Outcome {outcome = A.Failed (get (A.code "audit_unavailable")); exit_status = 4}))) in
        let s2 = crypto (A.sign signer second) in
        let public = crypto (C.Signing.public_key_to_bytes runtime public_key) in
        Printf.printf "public_key_sha256=%s\nsignature_1=%s\nmessage_2_sha256=%s\nsignature_2=%s\n"
          Digestif.SHA256.(to_hex (digest_string public)) s1.signature
          Digestif.SHA256.(to_hex (digest_string (A.message second))) s2.signature)
  | _ -> invalid_arg "unknown audit fixture mode"
