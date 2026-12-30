open Framework_db
module P = Postgres
module A = P.Adapter
module T = Caqti.Template.Row_type
module Q = Caqti.Template.Query
module R = Caqti.Template.Request
module M = Caqti.Template.Row_mult
type error = Database of Error.t | Drift of string | Unknown of string
  | History_order | Irreversible of string | Unsafe_ledger | Invalid_steps | Rollback_target_changed | Apply_target_changed
  | Snapshot_mismatch | Snapshot_target_not_empty | Store_exists | Store_pins | Store_missing | Store_current
  | Store_unsupported
let code = function
  | Database error -> Error.code error
  | Drift _ -> "migration_drift"
  | Unknown _ -> "unknown_migration"
  | History_order -> "migration_history_order"
  | Irreversible _ -> "irreversible_migration"
  | Unsafe_ledger -> "unsafe_migration_ledger"
  | Invalid_steps -> "invalid_steps"
  | Apply_target_changed -> "apply_target_changed"
  | Rollback_target_changed -> "rollback_target_changed"
  | Snapshot_mismatch -> "snapshot_mismatch"
  | Snapshot_target_not_empty -> "snapshot_target_not_empty"
  | Store_exists -> "audit_store_exists"
  | Store_pins -> "audit_store_pin_mismatch"
  | Store_missing -> "audit_store_missing"
  | Store_current -> "audit_store_current"
  | Store_unsupported -> "audit_store_unsupported"

let message = function
  | Database e -> Error.message e
  | Drift version -> "Migration checksum changed: " ^ version
  | Unknown version -> "Applied migration is absent from manifest: " ^ version
  | History_order -> "Migration history is not an ordered prefix of the manifest"
  | Irreversible version -> "Migration cannot be rolled back: " ^ version
  | Unsafe_ledger -> "Migration ledger must be owned exclusively by the migration role"
  | Apply_target_changed -> "The expected migration is not the next pending migration"
  | Rollback_target_changed -> "The expected migration is no longer the latest applied migration"
  | Snapshot_mismatch -> "Snapshot pins do not match the compiled migration prefix"
  | Snapshot_target_not_empty -> "Snapshot requires a fresh, empty application target"
  | Store_exists -> "The audit store is already installed"
  | Store_pins -> "The compiled audit-store migrations differ from their reviewed pins"
  | Store_missing -> "No audit store is installed"
  | Store_current -> "The audit store has no pending migration"
  | Store_unsupported -> "The audit store's pending migrations are not the ones this upgrade applies"
  | Invalid_steps -> "Rollback steps must be between 1 and 1024"
type state = Pending | Applied of int
type status = { version : string; name : string; checksum : string; state : state }
type direction = Up | Down
type step = { version : string; name : string; checksum : string; direction : direction; sql : string list }
type operation = Apply | Apply_version of Migration.t | Rollback of int option | Rollback_version of Migration.t
type selection_error = Step_count | Version_step_count | Version_required | Unknown_version | Checksum_mismatch

let select_apply ?version ?checksum manifest =
  Result.map (function None -> Apply | Some entry -> Apply_version entry)
    (Migration.verify manifest ~version ~checksum)

let select_rollback ?steps ?version ?checksum manifest =
  match steps, version, checksum with
  | Some n, _, _ when n < 1 || n > 1024 -> Error Step_count
  | _, None, Some _ -> Error Version_required
  | _, None, None -> Ok (Rollback steps)
  | Some n, Some _, _ when n <> 1 -> Error Version_step_count
  | _, Some version, _ ->
      match List.find_opt (fun entry -> Migration.version entry = version) (Migration.entries manifest) with
      | None -> Error Unknown_version
      | Some entry when Option.fold ~none:false ~some:((<>) (Migration.checksum entry)) checksum ->
          Error Checksum_mismatch
      | Some entry -> Ok (Rollback_version entry)

let selection_diagnostic = function
  | Step_count -> "invalid_steps", "--step must be between 1 and 1024"
  | Version_step_count -> "invalid_steps", "--expect-version selects exactly one migration"
  | Version_required -> "rollback_version_required", "--expect-checksum requires --expect-version"
  | Unknown_version -> "unknown_rollback_target", "Expected version must name a compiled migration"
  | Checksum_mismatch -> "rollback_checksum_mismatch", "The expected checksum differs from the compiled migration"

let ( let* ) = Result.bind
let db result = Result.map_error (fun e -> Database e) result
let request params row mult query = R.create R.Direct (params, row, mult) (fun _ -> query)
let static row mult sql = request T.unit row mult (Q.lit sql)
let command sql = static T.unit M.zero sql
let try_lock = static T.bool M.one "SELECT pg_catalog.pg_try_advisory_lock(18522069, 1)"
let schema_exists = static T.bool M.one "SELECT EXISTS (SELECT 1 FROM pg_catalog.pg_namespace WHERE nspname='framework_internal')"
let safe_schema = static T.bool M.one {|
SELECT n.nspowner=(SELECT oid FROM pg_catalog.pg_roles WHERE rolname=current_user)
 AND NOT EXISTS (SELECT 1 FROM pg_catalog.aclexplode(COALESCE(n.nspacl, pg_catalog.acldefault('n', n.nspowner))) a
 WHERE a.grantee<>n.nspowner) FROM pg_catalog.pg_namespace n WHERE n.nspname='framework_internal'
|}
let safe_table_sql = {|
SELECT c.relkind='r' AND c.relpersistence='p' AND c.relowner=(SELECT oid FROM pg_catalog.pg_roles WHERE rolname=current_user)
 AND NOT c.relrowsecurity AND NOT c.relforcerowsecurity AND NOT c.relispartition
 AND NOT EXISTS (SELECT FROM pg_catalog.pg_inherits WHERE inhparent=c.oid OR inhrelid=c.oid)
 AND NOT EXISTS (SELECT FROM pg_catalog.pg_rewrite WHERE ev_class=c.oid)
 AND NOT EXISTS (SELECT FROM pg_catalog.pg_trigger WHERE tgrelid=c.oid)
 AND (SELECT count(*) FROM pg_catalog.pg_attribute a
      WHERE a.attrelid=c.oid AND a.attnum>0 AND NOT a.attisdropped)=5
 AND NOT EXISTS (
   SELECT FROM (VALUES
     ('position','int8',-1,'a'), ('version','varchar',18,''), ('checksum','varchar',68,''),
     ('batch','int4',-1,''), ('applied_at','timestamptz',-1,'')
   ) AS spec(col,typ,typmod,identity_kind)
   WHERE NOT EXISTS (SELECT FROM pg_catalog.pg_attribute a
     WHERE a.attrelid=c.oid AND a.attname=spec.col AND a.attnum>0 AND NOT a.attisdropped
       AND a.atttypid=pg_catalog.to_regtype('pg_catalog.' || spec.typ)
       AND a.atttypmod=spec.typmod AND a.attidentity::text=spec.identity_kind
       AND a.attnotnull AND a.attgenerated=''))
 AND NOT EXISTS (
   SELECT FROM (VALUES ('version','p'), ('position','u')) AS required(col,kind)
   WHERE NOT EXISTS (SELECT FROM pg_catalog.pg_constraint k
     JOIN pg_catalog.pg_index i ON i.indexrelid=k.conindid AND i.indrelid=c.oid
     JOIN pg_catalog.pg_attribute a ON a.attrelid=c.oid AND a.attname=required.col
     WHERE k.conrelid=c.oid AND k.contype::text=required.kind AND k.conkey=ARRAY[a.attnum]
       AND NOT k.condeferrable AND k.convalidated AND i.indisunique AND i.indimmediate
       AND i.indisvalid AND i.indisready AND i.indislive))
 AND NOT EXISTS (SELECT 1 FROM pg_catalog.aclexplode(COALESCE(c.relacl, pg_catalog.acldefault('r', c.relowner))) a
 WHERE a.grantee<>c.relowner)
 AND NOT EXISTS (
   SELECT 1 FROM pg_catalog.pg_attribute col
   CROSS JOIN LATERAL pg_catalog.aclexplode(col.attacl) a
   WHERE col.attrelid=c.oid AND a.grantee<>c.relowner)
 AND EXISTS (
   SELECT 1 FROM pg_catalog.pg_attribute col
   JOIN pg_catalog.pg_depend d ON d.refobjid=col.attrelid AND d.refobjsubid=col.attnum
   JOIN pg_catalog.pg_class seq ON seq.oid=d.objid
   WHERE col.attrelid=c.oid AND col.attname='position' AND col.attidentity='a'
   AND d.classid='pg_catalog.pg_class'::pg_catalog.regclass AND d.refclassid=d.classid
   AND d.objsubid=0 AND d.deptype='i'
   AND seq.relkind='S' AND seq.relpersistence='p' AND seq.relnamespace=c.relnamespace AND seq.relowner=c.relowner
   AND NOT EXISTS (
     SELECT 1 FROM pg_catalog.aclexplode(COALESCE(seq.relacl, pg_catalog.acldefault('s', seq.relowner))) a
     WHERE a.grantee<>seq.relowner)),
 c.oid::bigint,
 EXISTS (SELECT FROM pg_catalog.pg_locks
   WHERE locktype='relation' AND relation=c.oid AND pid=pg_catalog.pg_backend_pid()
     AND granted AND mode IN ('ShareRowExclusiveLock','AccessExclusiveLock'))
 FROM pg_catalog.pg_class c
 JOIN pg_catalog.pg_namespace n ON n.oid=c.relnamespace
 WHERE n.nspname='framework_internal' AND c.relname='|}
type history_row = { position : int64; version : string; checksum : string; batch : int }

(* A ledger table in framework_internal. The application ledger and the
   separate audit-store ledger have the same validated shape; table names
   come only from the two fixed constants below. *)
type ledger = {
  table_exists : (unit, bool, [`One]) R.t;
  lock_ledger : (unit, unit, [`Zero]) R.t;
  safe_table : (unit, bool * int64 * bool, [`One]) R.t;
  history_query : (unit, int64 * string * string * int, [`Many | `One | `Zero]) R.t;
  insert : (string * string * int * int64 * int64, bool * int64, [`One]) R.t;
  delete : (string * string * int * int64 * int64, bool, [`One]) R.t;
  create_ledger_table : (unit, unit, [`Zero]) R.t;
}

let ledger_named table =
  let qualified = "framework_internal." ^ table in
  {
    table_exists = static T.bool M.one ("SELECT pg_catalog.to_regclass('" ^ qualified ^ "') IS NOT NULL");
    lock_ledger = command ("LOCK TABLE ONLY " ^ qualified ^ " IN SHARE ROW EXCLUSIVE MODE");
    safe_table = static T.(t3 bool int64 bool) M.one (safe_table_sql ^ table ^ "'");
    history_query = static
      T.(t4 int64 (Sql_type.Adapter.caqti (Sql_type.scalar (Sql_type.text ~max_bytes:14 ())))
           (Sql_type.Adapter.caqti (Sql_type.scalar (Sql_type.text ~max_bytes:64 ()))) int) M.zero_or_more
      ("SELECT position, left(version,15), left(checksum,65), batch FROM ONLY " ^ qualified ^
       " ORDER BY position DESC LIMIT 1025");
    insert = request T.(t5 (redacted string) (redacted string) int int64 int64) T.(t2 bool int64) M.one (Q.concat [
      Q.lit ("INSERT INTO " ^ qualified ^ " (version,checksum,batch) VALUES (");
      Q.param 0; Q.lit ","; Q.param 1; Q.lit ","; Q.param 2;
      Q.lit ") RETURNING version="; Q.param 0; Q.lit " AND checksum="; Q.param 1;
      Q.lit " AND batch="; Q.param 2; Q.lit " AND position>"; Q.param 3;
      Q.lit " AND tableoid::bigint="; Q.param 4; Q.lit ",position"]);
    delete = request T.(t5 (redacted string) (redacted string) int int64 int64) T.bool M.one (Q.concat [
      Q.lit ("DELETE FROM ONLY " ^ qualified ^ " WHERE version="); Q.param 0;
      Q.lit " AND checksum="; Q.param 1; Q.lit " AND batch="; Q.param 2;
      Q.lit " AND position="; Q.param 3; Q.lit " AND tableoid::bigint="; Q.param 4; Q.lit " RETURNING true"]);
    create_ledger_table = command ("CREATE TABLE " ^ qualified ^ {| (
 position BIGINT GENERATED ALWAYS AS IDENTITY UNIQUE NOT NULL,
 version VARCHAR(14) PRIMARY KEY CHECK (version ~ '^[0-9]{14}$'),
 checksum VARCHAR(64) NOT NULL CHECK (checksum ~ '^[0-9a-f]{64}$'),
 batch INTEGER NOT NULL CHECK (batch>0),
 applied_at TIMESTAMPTZ NOT NULL DEFAULT pg_catalog.clock_timestamp())
|});
  }

let application_ledger = ledger_named "framework_migrations"
let audit_store_ledger = ledger_named "framework_audit_migrations"

let read_rows l session =
  Result.map (List.map (fun (position,version,checksum,batch) -> {position;version;checksum;batch}))
    (A.collect session l.history_query ())

let insert_history l session oid after version checksum batch =
  let* matches, position = A.find session l.insert (version,checksum,batch,after,oid) in
  if matches then Ok {position;version;checksum;batch} else Error Error.Invalid_data

let delete_history l session oid row =
  let* matches = A.find session l.delete (row.version,row.checksum,row.batch,row.position,oid) in
  if matches then Ok () else Error Error.Invalid_data

let create_ledger_schema = command "CREATE SCHEMA IF NOT EXISTS framework_internal AUTHORIZATION CURRENT_USER"
let schema_ddl = [create_ledger_schema; command "REVOKE ALL ON SCHEMA framework_internal FROM PUBLIC"]
let rec iter f = function [] -> Ok () | x :: xs -> let* () = f x in iter f xs
let check_ledger l session =
  let* exists = db (A.find session schema_exists ()) in
  if not exists then Ok None else
  let* safe = db (A.find session safe_schema ()) in
  if not safe then Error Unsafe_ledger else
  let* exists = db (A.find session l.table_exists ()) in
  if not exists then Ok None else
  let* safe, oid, _ = db (A.find session l.safe_table ()) in
  if safe then Ok (Some oid) else Error Unsafe_ledger

let check_locked_ledger l session =
  let* schema_safe = A.find session safe_schema () in
  let* table_safe, oid, locked = A.find session l.safe_table () in
  if schema_safe && table_safe && locked then Ok oid else Error Error.Unsafe_role

let initialize_in_transaction l session =
  let* () = A.exec session create_ledger_schema () in
  let* schema_safe = A.find session safe_schema () in
  if not schema_safe then Error Error.Unsafe_role else
  let* () = A.exec session l.create_ledger_table () in
  let* () = A.exec session l.lock_ledger () in
  check_locked_ledger l session

let ledger_result = function Error Error.Unsafe_role -> Error Unsafe_ledger | other -> db other

let with_lock ~stdenv config f =
  match P.with_connection ~stdenv config (fun session ->
    (* Blocking inside SELECT pg_advisory_lock can hold an older snapshot
       that the concurrent index builder under this lock must wait for. *)
    let rec acquire () =
      match A.find session try_lock () with
      | Ok false -> Eio.Time.Mono.sleep stdenv#mono_clock 0.02; acquire ()
      | Ok true -> Ok ()
      | Error _ as error -> error in
    let seconds = float_of_int (P.Config.lock_timeout_ms config) /. 1000. in
    let locked =
      try Eio.Time.Timeout.run_exn (Eio.Time.Timeout.seconds stdenv#mono_clock seconds) acquire
      with Eio.Time.Timeout -> Error Error.Timeout in
    match locked with
    | Error e -> Ok (Error (Database e))
    | Ok () -> Ok (f session)) with
  | Error e -> Error (Database e)
  | Ok result -> result
let history ?(l = application_ledger) session manifest =
  let* ledger = check_ledger l session in
  let* rows = match ledger with Some _ -> db (read_rows l session) | None -> Ok [] in
  let rows = List.rev rows in
  if List.length rows > 1024 then Error History_order else
  let entries = Migration.entries manifest in
  let compiled = Hashtbl.create (List.length entries) in
  List.iter (fun m -> Hashtbl.add compiled (Migration.version m) m) entries;
  let rec check_known = function
    | [] -> Ok ()
    | {version;checksum;batch;_} :: rest ->
        if batch <= 0 || not (Migration.valid_version version) then Error History_order else
        match Hashtbl.find_opt compiled version with
        | None -> Error (Unknown version)
        | Some m when Migration.checksum m <> checksum -> Error (Drift version)
        | Some _ -> check_known rest in
  let* () = check_known rows in
  let rec prefix previous last_position entries rows = match entries, rows with
    | _, [] -> Ok ()
    | m :: ms, {version;batch;position;_} :: rest
        when position > last_position && Migration.version m = version && (batch = previous || batch - previous = 1) ->
        prefix batch position ms rest
    | _ -> Error History_order in
  let* () = prefix 0 0L entries rows in
  Ok (ledger, rows)
let latest_batch rows = List.fold_left (fun _ row -> row.batch) 0 rows
let selection manifest rows operation =
  let entries = Migration.entries manifest in
  let down selected =
    let* () = iter (fun m -> match Migration.down m with
      | None -> Error (Irreversible (Migration.version m)) | Some _ -> Ok ()) selected in
    Ok (Down, selected) in
  match operation with
  | Apply -> Ok (Up, List.drop (List.length rows) entries)
  | Apply_version expected ->
      (match List.nth_opt entries (List.length rows) with
       | Some next when Migration.version next = Migration.version expected &&
                        Migration.checksum next = Migration.checksum expected -> Ok (Up, [next])
       | _ -> Error Apply_target_changed)
  | Rollback_version expected ->
      (match List.rev rows with
       | {version;checksum;_} :: _ when version = Migration.version expected
           && checksum = Migration.checksum expected -> down [expected]
       | _ -> Error Rollback_target_changed)
  | Rollback (Some steps) when steps < 1 || steps > 1024 -> Error Invalid_steps
  | Rollback steps ->
      let applied = List.take (List.length rows) entries in
      let latest = latest_batch rows in
      let count = match steps with Some n -> n | None -> List.length (List.filter (fun row -> row.batch = latest) rows) in
      let selected = List.take count (List.rev applied) in
      down selected
let actions direction migration = match direction with Up -> Migration.up migration | Down -> Option.get (Migration.down migration)
let describe direction m = {version = Migration.version m; name = Migration.name m; checksum = Migration.checksum m;
  direction; sql = List.map Schema.sql (actions direction m)}
let status ~stdenv config manifest = with_lock ~stdenv config (fun session ->
  let* _, rows = history session manifest in
  (* Validated history is an ordered prefix of the compiled manifest. *)
  let describe m state : status = {version = Migration.version m; name = Migration.name m;
    checksum = Migration.checksum m; state} in
  let rec statuses applied rows entries = match rows, entries with
    | {batch;_} :: tail, m :: rest -> statuses (describe m (Applied batch) :: applied) tail rest
    | _, pending -> List.rev_append applied (List.map (fun m -> describe m Pending) pending) in
  Ok (statuses [] rows (Migration.entries manifest)))
let pretend ~stdenv config manifest operation = with_lock ~stdenv config (fun session ->
  let* _, rows = history session manifest in
  let* direction, migrations = selection manifest rows operation in
  Ok (List.map (describe direction) migrations))
exception Reviewed_history_changed

let execute_with_batches ~individual ~stdenv config manifest operation = with_lock ~stdenv config (fun session ->
  let* ledger, rows = history session manifest in
  let* direction, migrations = selection manifest rows operation in
  let changed = match direction with Up -> Apply_target_changed | Down -> Rollback_target_changed in
  let latest = latest_batch rows in
  let batches = if individual then List.length migrations else 1 in
  let rec run ledger expected index = function
    | [] -> Ok ()
    | migration :: rest ->
        let transaction () =
          let* oid = match ledger with
            | None -> initialize_in_transaction application_ledger session
            | Some _ ->
                let* () = A.exec session application_ledger.lock_ledger () in
                check_locked_ledger application_ledger session in
          (* The session advisory lock coordinates migrators. Hold the actual
             table lock through validation, DDL and the receipt for maintenance
             performed outside that protocol. *)
          let* current = read_rows application_ledger session in
          if Option.fold ~none:false ~some:((<>) oid) ledger || current <> expected then
            raise Reviewed_history_changed;
          let* () = iter (P.schema session) (actions direction migration) in
          let* expected = match direction, expected with
            | Down, row :: remaining ->
                let* () = delete_history application_ledger session oid row in
                Ok remaining
            | Down, [] -> raise Reviewed_history_changed
            | Up, _ ->
                let after = match expected with row :: _ -> row.position | [] -> 0L in
                let batch = latest + 1 + (if individual then index else 0) in
                let* row = insert_history application_ledger session oid after (Migration.version migration)
                    (Migration.checksum migration) batch in
                Ok (row :: expected) in
          Ok (oid, expected) in
        let* oid, expected = ledger_result (P.transaction_at Read_committed session transaction) in
        run (Some oid) expected (index + 1) rest in
  if direction = Up && migrations <> [] && latest > 2_147_483_647 - batches then Error History_order
  else
    let* () = try run ledger (List.rev rows) 0 migrations with Reviewed_history_changed -> Error changed in
    Ok (List.map (describe direction) migrations))
let execute ~stdenv config manifest operation =
  execute_with_batches ~individual:false ~stdenv config manifest operation
let up_stepwise ~stdenv config manifest =
  execute_with_batches ~individual:true ~stdenv config manifest Apply
let up ~stdenv config manifest = execute ~stdenv config manifest Apply
let rollback ?steps ~stdenv config manifest = execute ~stdenv config manifest (Rollback steps)

let empty_application_target = static T.bool M.one {|
SELECT EXISTS (
  SELECT FROM pg_catalog.pg_namespace n
  WHERE n.nspname='public' AND n.nspowner=(SELECT oid FROM pg_catalog.pg_roles WHERE rolname=current_user))
AND (SELECT count(*)=4 AND bool_and(nspname IN ('pg_catalog','pg_toast','information_schema','public'))
     FROM pg_catalog.pg_namespace)
AND NOT EXISTS (
  SELECT FROM pg_catalog.pg_depend d JOIN pg_catalog.pg_namespace n ON n.oid=d.refobjid
  WHERE d.refclassid='pg_catalog.pg_namespace'::pg_catalog.regclass AND n.nspname='public')
AND NOT EXISTS (SELECT FROM pg_catalog.pg_event_trigger)
AND NOT EXISTS (SELECT FROM pg_catalog.pg_extension WHERE extname<>'plpgsql')
AND NOT EXISTS (SELECT FROM pg_catalog.pg_publication)
AND NOT EXISTS (SELECT 1 FROM pg_catalog.pg_subscription WHERE subdbid=(
  SELECT oid FROM pg_catalog.pg_database WHERE datname=current_database()))
AND NOT EXISTS (SELECT FROM pg_catalog.pg_foreign_data_wrapper)
AND NOT EXISTS (SELECT FROM pg_catalog.pg_foreign_server)
AND NOT EXISTS (SELECT FROM pg_catalog.pg_language WHERE lanname NOT IN ('internal','c','sql','plpgsql'))
AND NOT EXISTS (SELECT FROM pg_catalog.pg_transform)
-- During normal allocation these PostgreSQL majors reserve OIDs below 16384
-- for initdb. Built-in casts and access methods can vary between releases.
AND NOT EXISTS (SELECT FROM pg_catalog.pg_cast WHERE oid >= 16384::pg_catalog.oid)
AND NOT EXISTS (SELECT FROM pg_catalog.pg_am WHERE oid >= 16384::pg_catalog.oid)
AND NOT EXISTS (SELECT FROM pg_catalog.pg_largeobject_metadata)
|}

let with_snapshot ~stdenv config manifest snapshot f =
  if not (Snapshot.matches snapshot manifest) then Error Snapshot_mismatch
  else with_lock ~stdenv config f

let preview_bootstrap ~stdenv config manifest snapshot =
  with_snapshot ~stdenv config manifest snapshot (fun session ->
    let* empty = db (A.find session empty_application_target ()) in
    if empty then Ok () else Error Snapshot_target_not_empty)

let bootstrap ~stdenv config manifest snapshot =
  with_snapshot ~stdenv config manifest snapshot (fun session ->
    let* applied = ledger_result (P.transaction_at Read_committed session (fun () ->
      let* empty = A.find session empty_application_target () in
      if not empty then Ok false else
      (* CREATE TABLE owns a fresh relation exclusively until this commit.
         Never adopt a ledger installed after the empty-target check. *)
      let* oid = initialize_in_transaction application_ledger session in
      let* () = iter (P.schema session) (Snapshot.actions snapshot) in
      let rec record after = function
        | [] -> Ok true
        | (version,checksum) :: rest ->
            let* row = insert_history application_ledger session oid after version checksum 1 in
            record row.position rest in
      record 0L (Snapshot.prefix snapshot))) in
    if applied then Ok () else Error Snapshot_target_not_empty)

module Audit_store = struct
  let pins manifest =
    List.map (fun m -> Migration.version m, Migration.checksum m) (Migration.entries manifest)

  let install ~stdenv config manifest ~pins:expected ~absent ~finish =
    let migrations = Migration.entries manifest in
    if migrations = [] || pins manifest <> expected then Error Store_pins
    else with_lock ~stdenv config (fun session ->
      let l = audit_store_ledger in
      let* installed = ledger_result (P.transaction_at Read_committed session (fun () ->
        let* recorded = A.find session l.table_exists () in
        let* free = absent session in
        if recorded || not free then Ok false else
        (* The ledger table is created on this transaction and owned
           exclusively by it until commit, like a bootstrap ledger. *)
        let* oid = initialize_in_transaction l session in
        let* () = iter (fun m -> iter (P.schema session) (Migration.up m)) migrations in
        let rec record after = function
          | [] -> Ok ()
          | m :: rest ->
              let* row = insert_history l session oid after (Migration.version m) (Migration.checksum m) 1 in
              record row.position rest in
        let* () = record 0L migrations in
        let* () = finish session in
        Ok true)) in
      if installed then Ok (List.map (describe Up) migrations) else Error Store_exists)

  (* Under the migration lock: the recorded history must be a prefix of the
     pinned manifest (checked by [history]), and only the unrecorded tail is
     applied, as one new batch on one transaction with [finish]. *)
  let upgrade ~stdenv config manifest ~pins:expected ~pending:names ~finish =
    let migrations = Migration.entries manifest in
    if migrations = [] || pins manifest <> expected then Error Store_pins
    else with_lock ~stdenv config (fun session ->
      let l = audit_store_ledger in
      let* ledger, rows = history ~l session manifest in
      match ledger, List.rev rows with
      | None, _ | Some _, [] -> Error Store_missing
      | Some oid, (last :: _ as newest_first) ->
          let pending = List.filteri (fun index _ -> index >= List.length newest_first) migrations in
          if pending = [] then Error Store_current
          else if List.map Migration.name pending <> names then Error Store_unsupported else
          let batch = latest_batch rows + 1 in
          let* () = ledger_result (P.transaction_at Read_committed session (fun () ->
            let* () = iter (fun m -> iter (P.schema session) (Migration.up m)) pending in
            let rec record after = function
              | [] -> Ok ()
              | m :: rest ->
                  let* row = insert_history l session oid after (Migration.version m) (Migration.checksum m) batch in
                  record row.position rest in
            let* () = record last.position pending in
            finish session)) in
          Ok (List.map (describe Up) pending))

  (* Under the migration lock: every pinned migration must be recorded
     (checked by [history]); [finish] alone then runs on one transaction.
     Nothing is applied or recorded. *)
  let repair ~stdenv config manifest ~pins:expected ~finish =
    let migrations = Migration.entries manifest in
    if migrations = [] || pins manifest <> expected then Error Store_pins
    else with_lock ~stdenv config (fun session ->
      let* ledger, rows = history ~l:audit_store_ledger session manifest in
      match ledger, rows with
      | None, _ | Some _, [] -> Error Store_missing
      | Some _, rows when List.length rows <> List.length migrations -> Error Store_unsupported
      | Some _, _ -> ledger_result (P.transaction_at Read_committed session (fun () -> finish session)))

  let status ~stdenv config manifest = with_lock ~stdenv config (fun session ->
    let* _, rows = history ~l:audit_store_ledger session manifest in
    let rec statuses applied rows entries = match rows, entries with
      | {batch;_} :: tail, m :: rest ->
          statuses ({version = Migration.version m; name = Migration.name m;
                     checksum = Migration.checksum m; state = Applied batch} :: applied) tail rest
      | _, pending -> List.rev_append applied (List.map (fun m ->
          {version = Migration.version m; name = Migration.name m; checksum = Migration.checksum m;
           state = Pending}) pending) in
    Ok (statuses [] rows (Migration.entries manifest)))
end

module Online = struct
  module Index = Schema.Index.Online
  type migration_error = error
  type error = Migration of migration_error | Target_unavailable | Needs_review | Attempt_changed | Capacity
    | Invalid_attempt | Invalid_confirmation
  type plan = {index:Schema.Index.t; name:string; sql:string; checksum:string}
  type state = Ready | Occupied | Invalid | Observed | Unresolved | Applied | Changed
  type report = {state:state; oid:int64 option; attempt:string option}

  let plan index =
    let name = Index.name index and sql = Index.create_sql index in
    let checksum = Digestif.SHA256.(to_hex (digest_string ("framework-online-index-v1\000" ^ sql))) in
    {index;name;sql;checksum}
  let name plan = plan.name
  let sql plan = plan.sql
  let checksum plan = plan.checksum

  let state_name = function
    | Ready -> "ready" | Occupied -> "occupied" | Invalid -> "invalid"
    | Observed -> "observed" | Unresolved -> "unresolved" | Applied -> "applied" | Changed -> "changed"
  let error_code = function
    | Migration error -> code error
    | Target_unavailable -> "index_target_unavailable"
    | Needs_review -> "index_needs_review"
    | Attempt_changed -> "index_attempt_changed"
    | Invalid_attempt -> "invalid_index_attempt"
    | Invalid_confirmation -> "invalid_index_recovery"
    | Capacity -> "index_journal_full"
  let error_message = function
    | Migration error -> message error
    | Target_unavailable -> "The migration login must own the declared standalone table"
    | Needs_review -> "Inspect the current index and attempt before authorizing another action"
    | Attempt_changed -> "The expected attempt or index evidence changed"
    | Invalid_attempt -> "Supply the exact inspected attempt identifier"
    | Invalid_confirmation -> "Confirm exactly one inspected OID or absence"
    | Capacity -> "The online index journal is full"

  type attempt = string
  type recovery = Absent of attempt | Present of attempt * int64

  let attempt text =
    let rec valid index =
      index = 36 ||
      (match index, text.[index] with
       | (8 | 13 | 18 | 23), character -> character = '-'
       | _, ('0'..'9' | 'a'..'f') -> true
       | _ -> false) && valid (index + 1) in
    if String.length text = 36 && valid 0 then Ok text else Error Invalid_attempt

  let confirm_absence attempt = Absent attempt
  let confirm_oid attempt oid =
    if oid > 0L && oid <= 4_294_967_295L then Ok (Present (attempt,oid))
    else Error Invalid_confirmation

  type catalog = {target:int64; object_oid:int64 option; usable:bool; invalid:bool}
  type entry = {checksum:string; target:int64; attempt:string; installed:int64}
  let from_db result = Result.map_error (fun error -> Migration (Database error)) result
  let reject error = Error (Migration error)

  let journal_exists = static T.bool M.one
    "SELECT pg_catalog.to_regclass('framework_internal.framework_online_indexes') IS NOT NULL"
  let safe_journal = static T.bool M.one {|
SELECT c.relkind='r' AND c.relpersistence='p' AND NOT c.relispartition
 AND c.relowner=(SELECT oid FROM pg_catalog.pg_roles WHERE rolname=session_user)
 AND NOT c.relrowsecurity AND NOT c.relforcerowsecurity
 AND NOT EXISTS (SELECT FROM pg_catalog.pg_inherits WHERE inhrelid=c.oid OR inhparent=c.oid)
 AND NOT EXISTS (SELECT FROM pg_catalog.pg_rewrite WHERE ev_class=c.oid)
 AND ARRAY(
   SELECT col.attname::text || ':' || pg_catalog.format_type(col.atttypid,col.atttypmod)
     FROM pg_catalog.pg_attribute col
    WHERE col.attrelid=c.oid AND col.attnum>0 AND NOT col.attisdropped
      AND col.attnotnull AND col.attidentity='' AND col.attgenerated=''
    ORDER BY col.attnum
 ) = ARRAY['slot:integer','name:character varying(63)','checksum:character varying(64)',
           'target:bigint','attempt:uuid','installed:bigint']
 AND c.relnatts=6
 AND (SELECT count(DISTINCT k.conkey) FROM pg_catalog.pg_constraint k
      JOIN pg_catalog.pg_index idx ON idx.indexrelid=k.conindid
      WHERE k.conrelid=c.oid AND k.convalidated AND idx.indrelid=c.oid
        AND idx.indisunique AND idx.indisvalid AND idx.indisready AND idx.indislive AND idx.indimmediate
        AND ((k.contype='p' AND k.conkey=ARRAY[1::smallint]) OR
             (k.contype='u' AND k.conkey IN (ARRAY[2::smallint], ARRAY[5::smallint]))))=3
 AND (SELECT count(DISTINCT pg_catalog.pg_get_expr(k.conbin,k.conrelid)) FROM pg_catalog.pg_constraint k
      WHERE k.conrelid=c.oid AND k.convalidated AND k.contype='c' AND NOT k.connoinherit
        AND pg_catalog.pg_get_expr(k.conbin,k.conrelid) IN (
          '((slot >= 1) AND (slot <= 1024))',
          '((target >= 1) AND (target <= ''4294967295''::bigint))',
          '((installed >= 0) AND (installed <= ''4294967295''::bigint))'))=3
 AND (SELECT count(*) FROM pg_catalog.pg_constraint k
      WHERE k.conrelid=c.oid AND k.contype NOT IN ('n'))=6
 AND NOT EXISTS (
   SELECT FROM pg_catalog.aclexplode(COALESCE(c.relacl,pg_catalog.acldefault('r',c.relowner))) acl
   WHERE acl.grantee<>c.relowner)
 AND NOT EXISTS (SELECT FROM pg_catalog.pg_attribute col
   CROSS JOIN LATERAL pg_catalog.aclexplode(col.attacl) a
   WHERE col.attrelid=c.oid AND a.grantee<>c.relowner)
 AND NOT EXISTS (SELECT FROM pg_catalog.pg_constraint k WHERE k.confrelid=c.oid AND k.contype='f')
 AND NOT EXISTS (SELECT FROM pg_catalog.pg_trigger t WHERE t.tgrelid=c.oid)
 FROM pg_catalog.pg_class c
 WHERE c.oid=pg_catalog.to_regclass('framework_internal.framework_online_indexes')|}
  let create_journal = command {|
CREATE TABLE framework_internal.framework_online_indexes (
 slot integer PRIMARY KEY CHECK (slot BETWEEN 1 AND 1024),
 name varchar(63) NOT NULL UNIQUE,
 checksum varchar(64) NOT NULL,
 target bigint NOT NULL CHECK (target BETWEEN 1 AND 4294967295),
 attempt uuid NOT NULL UNIQUE,
 installed bigint NOT NULL CHECK (installed BETWEEN 0 AND 4294967295)
)|}
  let lookup = request T.string T.(t2 string (t2 int64 (t2 string int64))) M.zero_or_one
    (Q.concat [Q.lit {|SELECT left(checksum,65), target, attempt::text, installed
      FROM framework_internal.framework_online_indexes WHERE name=|}; Q.param 0; Q.lit " LIMIT 2"])
  let insert_attempt = request T.(t2 string (t2 string int64))
    T.(t2 string (t2 string (t2 int64 (t2 string int64)))) M.zero_or_one
    (Q.concat [Q.lit {|INSERT INTO framework_internal.framework_online_indexes(slot,name,checksum,target,attempt,installed)
      SELECT slot,|}; Q.param 0; Q.lit ","; Q.param 1; Q.lit ","; Q.param 2;
      Q.lit {|,pg_catalog.gen_random_uuid(),0 FROM pg_catalog.generate_series(1,1024) AS candidate(slot)
      WHERE NOT EXISTS (SELECT FROM framework_internal.framework_online_indexes j WHERE j.slot=candidate.slot)
      ORDER BY slot LIMIT 1 RETURNING name,checksum,target,attempt::text,installed|}])
  let pin = T.(t2 string (t2 string (t2 string int64)))
  let pinned_row = [
    Q.lit " WHERE name="; Q.param 0; Q.lit " AND attempt=CAST("; Q.param 1;
    Q.lit " AS pg_catalog.uuid) AND checksum="; Q.param 2; Q.lit " AND target="; Q.param 3;
    Q.lit " AND installed=0 RETURNING name,attempt::text,installed) SELECT * FROM changed LIMIT 2"]
  let receipt = T.(t2 string (t2 string int64))
  let confirm = request T.(t2 pin int64) receipt M.zero_or_one
    (Q.concat ([Q.lit "WITH changed AS (UPDATE framework_internal.framework_online_indexes SET installed=";
      Q.param 4] @ pinned_row))
  let remove = request pin receipt M.zero_or_one
    (Q.concat (Q.lit "WITH changed AS (DELETE FROM framework_internal.framework_online_indexes" :: pinned_row))

  (* Each optional request emits at most two rows in SQL. A second row
     rejects the operation without materializing an unbounded result. *)
  let optional_row session query params =
    match from_db (A.collect session query params) with
    | Ok [] -> Ok None
    | Ok [value] -> Ok (Some value)
    | Ok _ -> reject Unsafe_ledger
    | Error _ as error -> error

  let checked_journal session =
    let* exists = from_db (A.find session schema_exists ()) in
    if not exists then Ok false else
    let* safe = from_db (A.find session safe_schema ()) in
    if not safe then reject Unsafe_ledger else
    let* exists = from_db (A.find session journal_exists ()) in
    if not exists then Ok false else
    let* safe = from_db (A.find session safe_journal ()) in
    if safe then Ok true else reject Unsafe_ledger

  let entry session plan =
    let* exists = checked_journal session in
    if not exists then Ok None else
    let* row = optional_row session lookup plan.name in
    Ok (Option.map (fun (checksum,(target,(attempt,installed))) -> {checksum;target;attempt;installed}) row)

  let initialize_journal session =
    let* exists = checked_journal session in
    if exists then Ok () else
    let* () = from_db (iter (fun q -> A.exec session q ()) schema_ddl) in
    let* () = from_db (A.exec session create_journal ()) in
    let* safe = checked_journal session in
    if safe then Ok () else reject Unsafe_ledger

  let catalog session plan =
    let query = static T.(t2 int64 (t2 int64 int)) M.one (Index.observe_sql plan.index) in
    let* target,(oid,state) = from_db (A.find session query ()) in
    if target = 0L then Error Target_unavailable else
    Ok {target;object_oid=(if oid = 0L then None else Some oid);usable=state=2;invalid=state=1}

  let report (plan : plan) (catalog : catalog) (entry : entry option) =
    let state = match entry with
      | Some row when row.checksum <> plan.checksum || row.target <> catalog.target -> Changed
      | Some row when row.installed <> 0L ->
          if catalog.usable && catalog.object_oid = Some row.installed then Applied else Changed
      | Some _ when catalog.object_oid = None -> Unresolved
      | None when catalog.object_oid = None -> Ready
      | _ when catalog.invalid -> Invalid
      | Some _ when catalog.usable -> Observed
      | _ -> Occupied in
    {state; oid=catalog.object_oid; attempt=Option.map (fun row -> row.attempt) entry}

  let run ~stdenv config f =
    match with_lock ~stdenv config (fun session -> Ok (f session)) with
    | Error e -> Error (Migration e)
    | Ok result -> result

  let in_transaction session f =
    let refused = ref None in
    match P.transaction_at P.Read_committed session (fun () ->
      match f () with
      | Error error -> refused := Some error; Error Error.Invalid_data
      | Ok result -> Ok result) with
    | Error Error.Invalid_data when Option.is_some !refused -> Error (Option.get !refused)
    | result -> from_db result

  let locked_catalog session plan =
    let* before = catalog session plan in
    let* () = from_db (A.exec session (command (Index.lock_table_sql plan.index)) ()) in
    let* after = catalog session plan in
    if before.target = after.target then Ok after else Error Attempt_changed

  let status ~stdenv config plan = run ~stdenv config (fun session ->
    let* catalog = catalog session plan in
    let* entry = entry session plan in
    Ok (report plan catalog entry))

  let reserve session plan = in_transaction session (fun () ->
    let* catalog = locked_catalog session plan in
    let* existing = entry session plan in
    if (report plan catalog existing).state <> Ready then Error Needs_review else
    let* () = initialize_journal session in
    let* reservation = optional_row session insert_attempt (plan.name,(plan.checksum,catalog.target)) in
    match reservation with
    | None -> Error Capacity
    | Some (name,(checksum,(target,(attempt,0L))))
      when name = plan.name && checksum = plan.checksum && target = catalog.target ->
        Ok (target,attempt)
    | Some _ -> reject Unsafe_ledger)

  let verified_attempt session (plan : plan) attempt =
    let* catalog = locked_catalog session plan in
    let* entry = entry session plan in
    match entry with
    | Some row when row.attempt = attempt && row.checksum = plan.checksum &&
                    row.target = catalog.target && row.installed = 0L -> Ok (catalog,row)
    | _ -> Error Attempt_changed

  let finish session plan ~attempt ~oid = in_transaction session (fun () ->
    let* catalog,row = verified_attempt session plan attempt in
    if not catalog.usable || catalog.object_oid <> Some oid then Error Attempt_changed else
    let pin = plan.name,(attempt,(plan.checksum,catalog.target)) in
    let* confirmed = optional_row session confirm (pin,oid) in
    if confirmed <> Some (plan.name,(attempt,oid)) then Error Attempt_changed else
    Ok (report plan catalog (Some {row with installed=oid})))

  let with_target_guard ~stdenv config plan f =
    match P.with_connection ~stdenv config (fun guard ->
      (* The read-committed guard holds the table lock without a retained
         snapshot between its short liveness checks. *)
      let* () = A.exec guard (command "SET application_name TO 'framework_index_guard'") () in
      let* () = A.exec guard (command "SET idle_in_transaction_session_timeout TO 0") () in
      let* version = A.find guard (static T.int M.one
        "SELECT pg_catalog.current_setting('server_version_num')::integer") () in
      let* () =
        if version >= 170000 then A.exec guard (command "SET transaction_timeout TO 0") ()
        else Ok () in
      Ok (in_transaction guard (fun () ->
        let* () = from_db (A.exec guard (command (Index.guard_table_sql plan.index)) ()) in
        f guard))) with
    | Error error -> from_db (Error error)
    | Ok result -> result

  let checked_build ~stdenv guard build =
    let heartbeat = static T.bool M.one "SELECT true" in
    let verify () = match A.find guard heartbeat () with
      | Ok true -> Ok ()
      | _ -> reject (Database Error.Commit_unknown) in
    let rec watch () =
      Eio.Time.Mono.sleep stdenv#mono_clock 0.05;
      (* A successful builder cancels this watcher. Let an in-flight
         heartbeat finish so cancellation does not close the live guard. *)
      let* () = Eio.Cancel.protect verify in
      watch () in
    let* () = verify () in
    let* () = Eio.Fiber.first build watch in
    verify ()

  let apply ~stdenv config plan = run ~stdenv config (fun session ->
    let* () = from_db (A.exec session (command "SET default_tablespace TO ''") ()) in
    let* () = from_db (A.exec session (command "SET client_connection_check_interval TO '100ms'") ()) in
    let* target,attempt = reserve session plan in
    with_target_guard ~stdenv config plan (fun guard ->
      let* before_build = catalog session plan in
      if before_build.target <> target || before_build.object_oid <> None then Error Needs_review else
      (* The reserved migration connection is outside a transaction block.
         The companion connection holds ACCESS SHARE through confirmation. *)
      let* () = checked_build ~stdenv guard (fun () ->
        match A.exec session (command plan.sql) () with
        | Ok () -> Ok ()
        | Error _ -> reject (Database Error.Commit_unknown)) in
      let* after_build = catalog session plan in
      match after_build.object_oid with
      | Some oid when after_build.target = target && after_build.usable -> finish session plan ~attempt ~oid
      | _ -> Error Needs_review))

  let recover ~stdenv config plan = function
    | Present (attempt,oid) ->
        run ~stdenv config (fun session -> finish session plan ~attempt ~oid)
    | Absent attempt -> run ~stdenv config (fun session ->
        in_transaction session (fun () ->
          let* catalog,_ = verified_attempt session plan attempt in
          if catalog.object_oid <> None then Error Needs_review else
          let* removed = optional_row session remove (plan.name,(attempt,(plan.checksum,catalog.target))) in
          if removed <> Some (plan.name,(attempt,0L)) then Error Attempt_changed else
          Ok (report plan catalog None)))

  let adopt ~stdenv config plan ~attempt:text ~oid =
    let* id = attempt text in
    let* decision = confirm_oid id oid in
    recover ~stdenv config plan decision

  let clear_absent ~stdenv config plan ~attempt:text =
    let* id = attempt text in
    recover ~stdenv config plan (confirm_absence id)
end
