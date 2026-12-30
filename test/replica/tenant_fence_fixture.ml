open Framework_db
module Pg = Postgres
module T = Pg.Tenant_standby
module Reader = Tenant_notes.Standby
module N = Tenant_notes
module Q = Query
module S = Sql_type

let ( let* ) = Result.bind
let checked = function Ok value -> value | Error _ -> failwith "tenant fence operation rejected"
let expect label expected actual = if actual <> expected then failwith label

let writer_login = "route_tenant_writer"
let reader_login = "route_tenant_reader"
let foreign_login = "route_foreign_reader"

let config ~user variable = checked (Pg.Config.local_runtime ~user ~uri:(Sys.getenv variable) ())
let expected_oid variable = Int64.of_string (Sys.getenv variable)

let approve repo reader =
  Reader.approve ~writer:repo ~reader
    ~system_identifier:(Sys.getenv "FRAMEWORK_TEST_FENCE_SYSTEM")
    ~timeline:(Int64.of_string (Sys.getenv "FRAMEWORK_TEST_FENCE_TIMELINE"))

let confirmed = function
  | Reader.Fenced (value, fence) -> value, fence
  | Reader.Committed_without_fence _ -> failwith "tenant repository commit did not produce a fence"

let bind_reader pool login login_oid tenant_id =
  Reader.bind ~pool ~login ~login_oid ~tenant_id

let check_lookup_layout () =
  let table = Q.table "demo_tenant_notes" in
  let id = Q.column table "id" S.int64 in
  let tenant = Q.column table "tenant_id" S.int64 in
  let outside = Q.column (Q.table "route_hidden_probe") "id" S.int64 in
  expect "tenant predicate cannot be defined on the identity column" (Error Error.Invalid_config)
    (T.lookup N.layout ~id ~tenant:id (Q.field id));
  expect "lookup projection cannot cross the declared tenant table" (Error Error.Invalid_config)
    (T.lookup N.layout ~id ~tenant (Q.field outside))

let create_in work repo ~key ~body = N.create (N.in_work repo work) ~key ~body

let exercise ~stdenv =
  let writer = config ~user:writer_login "FRAMEWORK_TEST_TENANT_WRITER" in
  let reader = config ~user:reader_login "FRAMEWORK_TEST_TENANT_READER" in
  let foreign = config ~user:foreign_login "FRAMEWORK_TEST_TENANT_FOREIGN" in
  Pg.with_pool ~stdenv writer (fun writer_pool ->
    Pg.with_pool ~stdenv reader (fun reader_pool ->
      Pg.with_pool ~stdenv foreign (fun foreign_pool ->
        check_lookup_layout ();
        let repo = checked (N.bind ~pool:writer_pool ~login:writer_login ~tenant_id:1L) in
        let own_oid = expected_oid "FRAMEWORK_TEST_TENANT_READER_OID" in
        let foreign_oid = expected_oid "FRAMEWORK_TEST_TENANT_FOREIGN_OID" in
        let own = checked (bind_reader reader_pool reader_login own_oid 1L) in
        let wrong_oid = checked (bind_reader reader_pool reader_login (Int64.succ own_oid) 1L) in
        let mismapped = checked (bind_reader foreign_pool foreign_login foreign_oid 1L) in
        let other_tenant = checked (bind_reader foreign_pool foreign_login foreign_oid 2L) in
        expect "different tenant cannot be paired at bootstrap" (Error Error.Invalid_config)
          (approve repo other_tenant);
        expect "a pool cannot substitute another login" (Error Error.Invalid_config)
          (bind_reader reader_pool foreign_login foreign_oid 1L);
        let same_login = checked (bind_reader writer_pool writer_login own_oid 1L) in
        expect "writer and standby require independent login pools" (Error Error.Invalid_config)
          (approve repo same_login);
        let approved = checked (approve repo own) in
        let foreign = checked (approve repo mismapped) in
        let wrong_oid = checked (approve repo wrong_oid) in
        let primary_as_reader = config ~user:reader_login "FRAMEWORK_TEST_TENANT_READER_ON_PRIMARY" in
        Pg.with_pool ~stdenv primary_as_reader (fun primary_reader ->
        let wrong_endpoint = checked (approve repo (checked (bind_reader primary_reader reader_login own_oid 1L))) in
        let rolled_back = Reader.run_fenced approved (fun work ->
          let* _ = create_in work repo ~key:"rolled-back" ~body:"uncommitted note" in
          Error Error.Conflict) in
        expect "tenant callback rollback returned an error" (Error Error.Conflict) rolled_back;
        let note, fence = confirmed (checked (Reader.run_fenced approved (fun work ->
          let repo = N.in_work repo work in
          let* note = N.create repo ~key:"confirmed" ~body:"provisional tenant edit" in
          let* updated = N.update repo note.id ~body:"committed tenant edit" in
          expect "enlisted update did not see its insert" true updated;
          let* note = N.find repo note.id in
          Option.to_result ~none:Error.Invalid_data note))) in
        let fresh_fence pairing = snd (confirmed (checked (Reader.run_fenced pairing (fun _ -> Ok ())))) in
        let foreign_fence = fresh_fence foreign in
        let wrong_oid_fence = fresh_fence wrong_oid in
        let wrong_endpoint_fence = fresh_fence wrong_endpoint in
        let unsafe = Error (Reader.Read_failed Error.Unsafe_role) in
        expect "approved wrapper fence is not transferable" (Error Reader.Fence_refused)
          (Reader.find_after foreign fence note.id);
        expect "same-tenant writer fence requires replay" (Error Reader.Fence_lag)
          (Reader.find_after approved fence note.id);
        expect "miswired reader also requires replay before proof" (Error Reader.Fence_lag)
          (Reader.find_after foreign foreign_fence note.id);
        expect "a primary reader cannot be used as a standby" (Error (Reader.Read_failed Error.Invalid_config))
          (Reader.find_after wrong_endpoint wrong_endpoint_fence note.id);
        print_endline "tenant-fence-paused";
        expect "initial replay handshake" "resumed" (read_line ());
        let visible = Ok (Some note) in
        expect "bound tenant reader sees replayed note" visible (Reader.find_after approved fence note.id);
        expect "fixed reader cannot see another tenant's note" (Ok None)
          (Reader.find_after approved fence 1L);
        expect "foreign role substitution refuses before reading" unsafe
          (Reader.find_after foreign foreign_fence note.id);
        expect "unapproved login OID refuses before reading" unsafe
          (Reader.find_after wrong_oid wrong_oid_fence note.id);
        print_endline "tenant-fence-caught-up";
        expect "overprivilege handshake" "overprivileged" (read_line ());
        expect "standby with tenant data UPDATE is refused" unsafe (Reader.find_after approved fence note.id);
        print_endline "tenant-fence-overprivilege-refused";
        expect "policy handshake" "invalid-policy" (read_line ());
        expect "a non-forced tenant policy is refused" unsafe (Reader.find_after approved fence note.id);
        print_endline "tenant-fence-policy-refused";
        expect "revocation pause handshake" "revocation-paused" (read_line ());
        let revoked_fence = fresh_fence approved in
        expect "new fence did not wait for revocation replay" (Error Reader.Fence_lag)
          (Reader.find_after approved revoked_fence note.id);
        expect "old fence should admit the still-visible pre-revocation snapshot" visible
          (Reader.find_after approved fence note.id);
        print_endline "tenant-fence-revocation-lag";
        expect "revocation replay handshake" "revocation-replayed" (read_line ());
        expect "replayed revocation failed through fresh fence" unsafe
          (Reader.find_after approved revoked_fence note.id);
        expect "replayed revocation failed through old fence" unsafe
          (Reader.find_after approved fence note.id);
        print_endline "tenant-fence-reader-revoked";
        expect "writer revocation handshake" "writer-revoked" (read_line ());
        expect "revoked writer must not invoke the unit callback" (Error Error.Unsafe_role)
          (Reader.run_fenced approved (fun _ -> failwith "revoked writer callback ran"));
        Ok ()))))

let handoff ~stdenv mode =
  let writer = config ~user:writer_login "FRAMEWORK_TEST_TENANT_WRITER" in
  let reader_uri = Sys.getenv "FRAMEWORK_TEST_TENANT_READER" in
  let longer = checked (Pg.Config.runtime ~statement_timeout_ms:10000 ~uri:reader_uri ()) in
  let reader = checked (Pg.Config.local_runtime_like ~primary:longer ~user:reader_login ~uri:reader_uri ()) in
  Pg.with_pool ~stdenv writer (fun writer ->
    Pg.with_pool ~stdenv reader (fun reader ->
      let repo = checked (N.bind ~pool:writer ~login:writer_login ~tenant_id:1L) in
      let login_oid = expected_oid "FRAMEWORK_TEST_TENANT_READER_OID" in
      let approved = checked (approve repo (checked (bind_reader reader reader_login login_oid 1L))) in
      let note = List.find (fun (note : N.note) -> note.key = "confirmed") (checked (N.list repo)) in
      let (),fence = confirmed (checked (Reader.run_fenced approved (fun _ -> Ok ()))) in
      print_endline "tenant-fence-handoff-ready";
      expect "reader handoff handshake" "read" (read_line ());
      let unsafe = Error (Reader.Read_failed Error.Unsafe_role) in
      (match mode with
       | "ddl" -> expect "existing read holds the prior policy" (Ok (Some note)) (Reader.find_after approved fence note.id)
       | "binding" ->
           expect "combined authorization cannot be mistaken for an absent lookup" unsafe
             (Reader.find_after approved fence Int64.max_int)
       | _ -> failwith "unknown tenant fence handoff");
      print_endline "tenant-fence-handoff-read";
      expect "fresh read handshake" "fresh" (read_line ());
      expect "fresh authorization did not observe the catalog change" unsafe
        (Reader.find_after approved fence note.id);
      Ok ()))

let unknown ~stdenv =
  let writer = config ~user:writer_login "FRAMEWORK_TEST_TENANT_WRITER" in
  Pg.with_pool ~stdenv writer (fun writer_pool ->
    let repo = checked (N.bind ~pool:writer_pool ~login:writer_login ~tenant_id:1L) in
    let reader = config ~user:reader_login "FRAMEWORK_TEST_TENANT_READER" in
    Pg.with_pool ~stdenv reader (fun reader ->
    let login_oid = expected_oid "FRAMEWORK_TEST_TENANT_READER_OID" in
    let approved = checked (approve repo (checked (bind_reader reader reader_login login_oid 1L))) in
    let outcome = Reader.run_fenced approved (fun work ->
      create_in work repo ~key:"unknown" ~body:"committed before lost acknowledgement") in
    expect "a lost tenant COMMIT acknowledgement returned a fence" (Error Error.Commit_unknown) outcome;
    Ok ()))

let acl ~stdenv =
  let writer_config = config ~user:writer_login "FRAMEWORK_TEST_TENANT_WRITER" in
  let reader_config = config ~user:reader_login "FRAMEWORK_TEST_TENANT_READER" in
  Pg.with_pool ~stdenv writer_config (fun writer ->
    Pg.with_pool ~stdenv reader_config (fun reader ->
      let repo = checked (N.bind ~pool:writer ~login:writer_login ~tenant_id:1L) in
      let oid = expected_oid "FRAMEWORK_TEST_TENANT_READER_OID" in
      let pair = checked (approve repo (checked (bind_reader reader reader_login oid 1L))) in
      let (), fence = confirmed (checked (Reader.run_fenced pair (fun _ -> Ok ()))) in
      let rec probes remaining =
        match read_line () with
        | "finish" -> Ok ()
        | "probe" when remaining > 0 ->
            (* An ordinary fresh runtime connection still completes its
               startup checks under these scoped relation grants. *)
            let* () = Pg.with_pool ~stdenv reader_config (fun fresh -> Pg.use fresh (fun _ -> Ok ())) in
            (match Reader.find_after pair fence 1L with
             | Ok None -> print_endline "tenant-acl-admitted"
             | Error (Reader.Read_failed Error.Unsafe_role) -> print_endline "tenant-acl-refused"
             | Error (Reader.Read_failed code) -> failwith ("tenant ACL lookup: " ^ Error.code code)
             | Error Reader.Fence_lag -> failwith "tenant ACL lookup reported lag"
             | Error Reader.Fence_refused -> failwith "tenant ACL lookup refused the fence"
             | Ok (Some _) -> failwith "missing tenant ACL test row unexpectedly returned");
            probes (remaining - 1)
        | _ -> failwith "unexpected tenant ACL command" in
      print_endline "tenant-acl-ready";
      probes 20))

let migrate ~stdenv =
  let module M = Framework_migrate.Migration in
  let config = checked (Pg.Config.migration ~uri:(Sys.getenv "FRAMEWORK_TEST_MIGRATION_URI") ()) in
  let migrations = [M20261203000001_create_notes.migration; M20261204050000_create_tenant_storage.migration] in
  Result.map (fun _ -> ()) (Framework_migrate.Migrator.up ~stdenv config (M.manifest migrations))

let () = Eio_main.run @@ fun env ->
  let stdenv = (env :> Caqti_eio.stdenv) in
  match List.tl (Array.to_list Sys.argv) with
  | ["migrate"] -> ignore (checked (migrate ~stdenv)); print_endline "tenant-fence-migrated"
  | ["writer-grants"] ->
      List.iter (fun stmt -> print_endline (Schema.sql stmt ^ ";")) (Schema.Tenant_v1.grants ~login:writer_login N.layout)
  | ["route"] -> ignore (checked (exercise ~stdenv)); print_endline "tenant-fence-verified"
  | ["handoff";mode] -> ignore (checked (handoff ~stdenv mode)); print_endline "tenant-fence-handoff-verified"
  | ["unknown"] -> ignore (checked (unknown ~stdenv)); print_endline "tenant-fence-unknown"
  | ["acl"] -> ignore (checked (acl ~stdenv)); print_endline "tenant-acl-complete"
  | _ -> failwith "unknown tenant fence fixture command"
