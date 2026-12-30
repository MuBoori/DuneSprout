open Framework_db
open Framework_migrate
module P = Postgres
module M = Migrator
let dbget = function Ok v -> v | Error e -> Alcotest.fail (Error.message e)
let get = function Ok v -> v | Error e -> Alcotest.fail (M.message e)
let expect expected = function
  | Error actual when actual = expected -> ()
  | Error actual -> Alcotest.fail ("Unexpected: " ^ M.message actual)
  | Ok _ -> Alcotest.fail "Expected migration failure"
let sql env query = Eio.Process.run (Eio.Stdenv.process_mgr env)
  [Sys.getenv "FRAMEWORK_TEST_PSQL"; "-X"; "-q"; "-v"; "ON_ERROR_STOP=1";
   "-h"; Sys.getenv "FRAMEWORK_TEST_SOCKET"; "-U"; "framework_admin"; "-d"; "framework_test"; "-c"; query]
let migration_config ?lock_timeout_ms () =
  dbget (P.Config.migration ?lock_timeout_ms ~uri:(Sys.getenv "FRAMEWORK_TEST_MIGRATION_URI") ())
let with_case ?lock_timeout_ms f = Eio_main.run (fun env ->
  sql env "DROP SCHEMA IF EXISTS framework_internal CASCADE; DROP SCHEMA public CASCADE; CREATE SCHEMA public AUTHORIZATION framework_migrator; GRANT USAGE ON SCHEMA public TO framework_app; ALTER DEFAULT PRIVILEGES FOR ROLE framework_migrator IN SCHEMA public GRANT SELECT,INSERT,UPDATE,DELETE ON TABLES TO framework_app; ALTER DEFAULT PRIVILEGES FOR ROLE framework_migrator IN SCHEMA public GRANT USAGE,SELECT ON SEQUENCES TO framework_app;";
  f env (env :> Caqti_eio.stdenv) (migration_config ?lock_timeout_ms ()))
let table = Query.table "migration_notes"
let other = Query.table "migration_other"
let first () = Migration.create ~version:"20261203000001" ~name:"create_notes"
  ~up:[Schema.create_table table [Schema.id "id"; Schema.column "body" (Sql_type.text ())]] ~down:(Some [Schema.drop_table table])
let second ?(down = Some [Schema.drop_index "notes_body_index"]) () =
  Migration.create ~version:"20261203000002" ~name:"index_notes"
    ~up:[Schema.create_index ~name:"notes_body_index" table ["body"]] ~down
let third () = Migration.create ~version:"20261203000003" ~name:"create_other"
  ~up:[Schema.create_table other [Schema.id "id"]] ~down:(Some [Schema.drop_table other])
let statuses stdenv config manifest = get (M.status ~stdenv config manifest)
let count_applied rows = List.length (List.filter (fun (s : M.status) -> match s.state with Applied _ -> true | Pending -> false) rows)
let invalid f = try f (); Alcotest.fail "Expected invalid definition" with Invalid_argument _ -> ()
let definitions () =
  let a = first () and b = second () in
  invalid (fun () -> ignore (Migration.manifest [b;a]));
  invalid (fun () -> ignore (Migration.manifest [a;a]));
  invalid (fun () -> ignore (Migration.create ~version:"bad" ~name:"bad" ~up:[] ~down:None));
  Alcotest.(check bool) "down is checksummed" true (Migration.checksum b <> Migration.checksum (second ~down:None ()))
let lifecycle () = with_case (fun _ stdenv config ->
  let one = Migration.manifest [first ()] in
  let all = Migration.manifest [first (); second (); third ()] in
  Alcotest.(check int) "pending" 0 (count_applied (statuses stdenv config all));
  Alcotest.(check int) "preview all" 3 (List.length (get (M.pretend ~stdenv config all Apply)));
  Alcotest.(check int) "preview did not apply" 0 (count_applied (statuses stdenv config all));
  Alcotest.(check int) "batch one" 1 (List.length (get (M.up ~stdenv config one)));
  Alcotest.(check int) "batch two" 2 (List.length (get (M.up ~stdenv config all)));
  Alcotest.(check int) "idempotent" 0 (List.length (get (M.up ~stdenv config all)));
  Alcotest.(check int) "step rollback" 1 (List.length (get (M.rollback ~steps:1 ~stdenv config all)));
  Alcotest.(check int) "remaining latest batch" 1 (List.length (get (M.rollback ~stdenv config all)));
  Alcotest.(check int) "only first remains" 1 (count_applied (statuses stdenv config all));
  ignore (get (M.rollback ~stdenv config all));
  Alcotest.(check int) "empty" 0 (count_applied (statuses stdenv config all));
  Alcotest.(check int) "empty rollback" 0 (List.length (get (M.rollback ~stdenv config all))))
let stepwise_resume () = with_case (fun env stdenv config ->
  let all = Migration.manifest [first (); second (); third ()] in
  let batches () = List.map (fun (row:M.status) -> match row.state with
    | Pending -> 0 | Applied n -> n) (statuses stdenv config all) in
  sql env "CREATE TABLE public.migration_other (blocker integer)";
  (match M.up_stepwise ~stdenv config all with
   | Error (M.Database _) -> () | _ -> Alcotest.fail "expected a conflicting third migration");
  Alcotest.(check (list int)) "durable prefix" [1;2;0] (batches ());
  sql env "DROP TABLE public.migration_other";
  Alcotest.(check int) "resume applies one" 1 (List.length (get (M.up_stepwise ~stdenv config all)));
  Alcotest.(check (list int)) "separate batches" [1;2;3] (batches ());
  Alcotest.(check int) "empty repeat" 0 (List.length (get (M.up_stepwise ~stdenv config all)));
  ignore (get (M.rollback ~stdenv config all));
  Alcotest.(check (list int)) "default rollback removes last only" [1;2;0] (batches ()))

let renames () = with_case (fun env stdenv config ->
  let title = Query.column other "title" (Sql_type.text ()) in
  let body = Query.column other "body" (Sql_type.text ()) in
  let rename_table = Schema.rename_table table ~to_:other in
  let rename_body = Schema.rename_column body ~to_:title in
  invalid (fun () -> ignore (Schema.rename_table table ~to_:table));
  invalid (fun () -> ignore (Schema.rename_column body ~to_:body));
  invalid (fun () -> ignore (Schema.rename_column body ~to_:(Query.column table "title" (Sql_type.text ()))));
  invalid (fun () -> ignore (Schema.rename_column body ~to_:(Query.column other "title" (Sql_type.text ~max_bytes:8 ()))));
  let manifest actions = Migration.manifest [first (); Migration.create ~version:"20261203000002"
    ~name:"rename_notes" ~up:actions ~down:(Some [Schema.rename_column title ~to_:body;
      Schema.rename_table other ~to_:table])] in
  ignore (get (M.up ~stdenv config (Migration.manifest [first ()])));
  sql env "INSERT INTO public.migration_notes(body) VALUES ('preserved')";
  let collision = Query.column other "id" (Sql_type.text ()) in
  let failed = manifest [rename_table; Schema.rename_column body ~to_:collision] in
  (match M.up ~stdenv config failed with Error (M.Database _) -> () | _ -> Alcotest.fail "expected rename collision");
  Alcotest.(check int) "failed rename left ledger intact" 1 (count_applied (statuses stdenv config failed));
  let all = manifest [rename_table; rename_body] in
  ignore (get (M.up ~stdenv config all));
  sql env "DO $$ BEGIN IF (SELECT title FROM public.migration_other WHERE id=1) IS DISTINCT FROM 'preserved' THEN RAISE EXCEPTION 'row changed'; END IF; END $$";
  ignore (get (M.rollback ~steps:1 ~stdenv config all));
  sql env "DO $$ BEGIN IF (SELECT body FROM public.migration_notes WHERE id=1) IS DISTINCT FROM 'preserved' THEN RAISE EXCEPTION 'rollback changed row'; END IF; END $$")

let multiple_columns () = with_case (fun env stdenv config ->
  let quantity = Query.column table "quantity" Sql_type.int64 in
  let label_type = Sql_type.option (Sql_type.text ()) in
  let label = Query.column table "label" label_type in
  let quantity_def = Schema.Default.column quantity 7L in
  let label_def = Schema.column "label" label_type in
  let add rest = Schema.add_columns table quantity_def rest in
  let historical = {|ALTER TABLE "public"."migration_notes" ADD COLUMN "quantity" BIGINT NOT NULL DEFAULT 7|} in
  Alcotest.(check string) "historical SQL" historical (Schema.sql (Schema.add_column table quantity_def));
  Alcotest.(check string) "singleton retains historical SQL" historical (Schema.sql (add []));
  Alcotest.(check string) "one ALTER statement in declaration order"
    (historical ^ {|, ADD COLUMN "label" TEXT CHECK (octet_length("label") <= 4096)|})
    (Schema.sql (add [label_def]));
  invalid (fun () -> ignore (add [quantity_def]));
  invalid (fun () -> ignore (add [Schema.Default.column (Query.column other "extra" Sql_type.int64) 0L]));
  invalid (fun () -> ignore (Schema.add_columns table (Schema.id "one") [Schema.id "two"]));
  let extras = List.init 31 (fun i -> Schema.column ("extra_" ^ string_of_int i) label_type) in
  ignore (add extras);
  invalid (fun () -> ignore (add (label_def :: extras)));
  let drop rest = Schema.drop_columns label rest in
  let single_drop = {|ALTER TABLE "public"."migration_notes" DROP COLUMN "label" RESTRICT|} in
  Alcotest.(check string) "historical drop" single_drop (Schema.sql (Schema.drop_column label));
  Alcotest.(check string) "singleton drop" single_drop (Schema.sql (drop []));
  Alcotest.(check string) "ordered restricted drops"
    (single_drop ^ {|, DROP COLUMN "quantity" RESTRICT|}) (Schema.sql (drop [Schema.Field quantity]));
  invalid (fun () -> ignore (drop [Schema.Field label]));
  invalid (fun () -> ignore (drop [Schema.Field (Query.column other "quantity" Sql_type.int64)]));
  let fields = List.init 31 (fun i -> Schema.Field (Query.column table ("extra_" ^ string_of_int i) label_type)) in
  ignore (drop fields);
  invalid (fun () -> ignore (drop (Schema.Field quantity :: fields)));
  let manifest rest = Migration.manifest [first (); Migration.create ~version:"20261203000002"
    ~name:"extend_notes" ~up:[add rest]
    ~down:(Some [drop [Schema.Field quantity]])] in
  ignore (get (M.up ~stdenv config (Migration.manifest [first ()])));
  sql env "INSERT INTO public.migration_notes(body) VALUES ('kept')";
  let collision = manifest [Schema.column "body" label_type] in
  (match M.up ~stdenv config collision with Error (M.Database _) -> () | _ -> Alcotest.fail "expected duplicate existing column");
  Alcotest.(check int) "failed expansion left ledger intact" 1 (count_applied (statuses stdenv config collision));
  let original () = sql env "DO $$ BEGIN IF EXISTS (SELECT FROM information_schema.columns WHERE table_schema='public' AND table_name='migration_notes' AND column_name IN ('quantity','label')) OR (SELECT body FROM public.migration_notes) IS DISTINCT FROM 'kept' THEN RAISE EXCEPTION 'original shape or row changed'; END IF; END $$" in
  original ();
  let all = manifest [label_def] in
  ignore (get (M.up ~stdenv config all));
  sql env "DO $$ BEGIN IF (SELECT quantity=7 AND label IS NULL AND body='kept' FROM public.migration_notes) IS DISTINCT FROM true THEN RAISE EXCEPTION 'unexpected expansion'; END IF; END $$";
  sql env "CREATE VIEW public.note_quantity AS SELECT quantity FROM public.migration_notes";
  (match M.rollback ~steps:1 ~stdenv config all with
   | Error (M.Database _) -> () | _ -> Alcotest.fail "dependent view must block grouped rollback");
  Alcotest.(check int) "failed rollback retained both ledger rows" 2 (count_applied (statuses stdenv config all));
  sql env "DO $$ BEGIN IF (SELECT label IS NULL AND quantity=7 FROM public.migration_notes) IS DISTINCT FROM true OR (SELECT quantity FROM public.note_quantity) IS DISTINCT FROM 7 THEN RAISE EXCEPTION 'partial grouped rollback'; END IF; END $$";
  sql env "DROP VIEW public.note_quantity";
  ignore (get (M.rollback ~steps:1 ~stdenv config all));
  original ())

let contract_column () = with_case (fun env stdenv config ->
  let body = Query.column table "body" (Sql_type.text ()) in
  let base = Migration.manifest [first ()] in
  let manifest = Migration.manifest [first (); Migration.create
    ~version:"20261203000002" ~name:"retire_body"
    ~up:[Schema.drop_column body] ~down:None] in
  ignore (get (M.up ~stdenv config base));
  sql env "INSERT INTO public.migration_notes(body) VALUES ('kept'); CREATE VIEW public.note_bodies AS SELECT body FROM public.migration_notes";
  (match M.up ~stdenv config manifest with
   | Error (M.Database _) -> () | _ -> Alcotest.fail "expected dependent view to block removal");
  Alcotest.(check int) "blocked contraction stayed pending" 1 (count_applied (statuses stdenv config manifest));
  sql env "DO $$ BEGIN IF (SELECT body FROM public.note_bodies) IS DISTINCT FROM 'kept' THEN RAISE EXCEPTION 'dependent view changed'; END IF; END $$";
  sql env "DROP VIEW public.note_bodies";
  ignore (get (M.up ~stdenv config manifest));
  sql env "DO $$ BEGIN IF EXISTS (SELECT FROM information_schema.columns WHERE table_schema='public' AND table_name='migration_notes' AND column_name='body') OR (SELECT id FROM public.migration_notes) IS DISTINCT FROM 1 THEN RAISE EXCEPTION 'unexpected contraction'; END IF; END $$";
  Alcotest.(check int) "recorded contraction" 2 (count_applied (statuses stdenv config manifest)))

let rolling_nullability () = with_case ~lock_timeout_ms:100 (fun env stdenv config ->
  let bounded = Sql_type.text ~max_bytes:16 () in
  let optional = Query.column table "label" (Sql_type.option bounded) in
  let required = Query.column table "label" bounded in
  let tighten = Schema.set_not_null optional ~to_:required in
  let relax = Schema.drop_not_null required ~to_:optional in
  invalid (fun () -> ignore (Schema.set_not_null optional ~to_:(Query.column other "label" bounded)));
  invalid (fun () -> ignore (Schema.drop_not_null required ~to_:(Query.column table "other" (Sql_type.option bounded))));
  invalid (fun () -> ignore (Schema.set_not_null optional ~to_:(Query.column table "label" (Sql_type.text ()))));
  let expand = Migration.create ~version:"20261203000002" ~name:"add_optional_label"
    ~up:[Schema.add_column table (Schema.column "label" (Sql_type.option bounded))]
    ~down:(Some [Schema.drop_column optional]) in
  let contract = Migration.create ~version:"20261203000003" ~name:"require_label"
    ~up:[tighten] ~down:(Some [relax]) in
  let all = Migration.manifest [first (); expand; contract] in
  let text = Sql_type.text () in
  let body = Query.column table "body" text and id = Query.column table "id" Sql_type.int64 in
  let labels column = Query.select table ~params:Sql_type.unit (Query.field column)
    ~where:Query.all ~order_by:[Query.asc id] ~limit:10 in
  let legacy = Query.insert table ~params:(Sql_type.scalar text)
    [Query.set body (Query.param text)] ~returning:(Query.field id) in
  let current = Query.insert table ~params:(Sql_type.pair (Sql_type.scalar text) (Sql_type.scalar bounded))
    [Query.set body (Query.left (Query.param text));
     Query.set required (Query.right (Sql_type.scalar text) (Query.param bounded))]
    ~returning:(Query.field id) in
  ignore (get (M.up ~stdenv config (Migration.manifest [first ()])));
  let runtime = dbget (P.Config.runtime ~uri:(Sys.getenv "FRAMEWORK_TEST_APP_URI") ()) in
  dbget (P.with_connection ~stdenv runtime (fun writer ->
    let write statement parameters = ignore (dbget (P.find writer statement parameters)) in
    write legacy "before expansion";
    ignore (get (M.up ~stdenv config (Migration.manifest [first (); expand])));
    write legacy "old writer";
    write current ("new writer","new");
    Alcotest.(check (list (option string))) "read during expansion" [None; None; Some "new"]
      (dbget (P.collect writer (labels optional) ()));
    (match M.up ~stdenv config all with Error (M.Database _) -> () | _ -> Alcotest.fail "expected historical null to block contraction");
    Alcotest.(check int) "failed contraction left pending" 2 (count_applied (statuses stdenv config all));
    sql env "SET ROLE framework_app; UPDATE public.migration_notes SET label='backfilled' WHERE label IS NULL";
    dbget (P.transaction writer (fun () ->
      write current ("in flight","new");
      expect (M.Database Error.Timeout) (M.up ~stdenv config all);
      Ok ()));
    ignore (get (M.up ~stdenv config all));
    write current ("after contraction","new");
    (match P.with_connection ~stdenv runtime (fun obsolete -> P.find obsolete legacy "retired writer") with
     | Error Error.Conflict -> () | _ -> Alcotest.fail "expected obsolete insert to be refused");
    Alcotest.(check (list string)) "required rows after contraction"
      ["backfilled"; "backfilled"; "new"; "new"; "new"] (dbget (P.collect writer (labels required) ()));
    ignore (get (M.rollback ~steps:1 ~stdenv config all));
    write legacy "old writer resumed";
    Ok ())))

let integer_widening () = with_case ~lock_timeout_ms:100 (fun env stdenv config ->
  let narrow = Query.column table "quantity" Sql_type.int32 in
  let wide = Query.column table "quantity" Sql_type.int64 in
  let optional_old = Query.column table "spare" (Sql_type.option Sql_type.int32) in
  let optional_new = Query.column table "spare" (Sql_type.option Sql_type.int64) in
  let widen = Schema.widen_integer narrow ~to_:wide in
  let widen_optional = Schema.widen_optional_integer optional_old ~to_:optional_new in
  invalid (fun () -> ignore (Schema.widen_integer narrow
    ~to_:(Query.column other "quantity" Sql_type.int64)));
  invalid (fun () -> ignore (Schema.widen_integer narrow
    ~to_:(Query.column table "different" Sql_type.int64)));
  let base = Migration.create ~version:"20261203000001" ~name:"integer_columns"
    ~up:[Schema.create_table table [Schema.id "id";
      Schema.Default.column ~unique:true narrow 7l;
      Schema.column "spare" (Sql_type.option Sql_type.int32);
      Schema.column "legacy" (Sql_type.option Sql_type.int)]]
    ~down:(Some [Schema.drop_table table]) in
  let manifest up = Migration.manifest [base; Migration.create ~version:"20261203000002"
    ~name:"widen_integer_columns" ~up ~down:None] in
  let all = manifest [widen; widen_optional] in
  let failed = manifest [widen; Schema.drop_column (Query.column table "missing" Sql_type.int64)] in
  let id = Query.column table "id" Sql_type.int64 in
  let rows required optional = Query.select table ~params:Sql_type.unit
    (Query.pair (Query.field required) (Query.field optional))
    ~where:Query.all ~order_by:[Query.asc id] ~limit:10 in
  let insert scalar column =
    Query.insert table ~params:(Sql_type.scalar scalar) [Query.set column (Query.param scalar)]
      ~returning:(Query.field id) in
  ignore (get (M.up ~stdenv config (Migration.manifest [base])));
  let runtime = dbget (P.Config.runtime ~uri:(Sys.getenv "FRAMEWORK_TEST_APP_URI") ()) in
  let app run = dbget (P.with_connection ~stdenv runtime run) in
  let old_value = Int32.min_int in
  ignore (app (fun session -> P.find session (insert Sql_type.int32 narrow) old_value));
  sql env "INSERT INTO public.migration_notes(spare) VALUES (2147483647)";
  let refuses action =
    let mismatch = manifest [action] in
    (match M.up ~stdenv config mismatch with Error (M.Database _) -> ()
     | _ -> Alcotest.fail "expected live descriptor mismatch");
    Alcotest.(check int) "mismatched widening remains pending" 1 (count_applied (statuses stdenv config mismatch)) in
  refuses (Schema.widen_optional_integer
    (Query.column table "legacy" (Sql_type.option Sql_type.int32))
    ~to_:(Query.column table "legacy" (Sql_type.option Sql_type.int64)));
  refuses (Schema.widen_integer (Query.column table "spare" Sql_type.int32)
    ~to_:(Query.column table "spare" Sql_type.int64));
  (match M.up ~stdenv config failed with Error (M.Database _) -> () | _ -> Alcotest.fail "expected atomic DDL refusal");
  Alcotest.(check int) "failed widening remains pending" 1 (count_applied (statuses stdenv config failed));
  sql env "DO $$ BEGIN IF (SELECT pg_typeof(quantity) FROM public.migration_notes WHERE id=1) IS DISTINCT FROM 'integer'::regtype THEN RAISE EXCEPTION 'widening was not rolled back'; END IF; END $$";
  Alcotest.(check (list (pair int32 (option int32)))) "typed integer values before widening"
    [old_value,None; 7l,Some Int32.max_int] (app (fun session -> P.collect session (rows narrow optional_old) ()));
  dbget (P.with_connection ~stdenv runtime (fun session ->
    P.transaction session (fun () ->
      ignore (dbget (P.collect session (rows narrow optional_old) ()));
      expect (M.Database Error.Timeout) (M.up ~stdenv config all);
      Ok ())));
  ignore (get (M.up ~stdenv config all));
  Alcotest.(check int) "widening recorded" 2 (count_applied (statuses stdenv config all));
  sql env "DO $$ BEGIN IF (SELECT pg_typeof(quantity) FROM public.migration_notes WHERE id=1) IS DISTINCT FROM 'bigint'::regtype OR (SELECT pg_typeof(spare) FROM public.migration_notes WHERE id=1) IS DISTINCT FROM 'bigint'::regtype THEN RAISE EXCEPTION 'unexpected target types'; END IF; END $$";
  let new_value = Int64.succ (Int64.of_int32 Int32.max_int) in
  ignore (app (fun session -> P.find session (insert Sql_type.int64 wide) new_value));
  (match P.with_connection ~stdenv runtime (fun session -> P.find session (insert Sql_type.int64 wide) 7L) with
   | Error Error.Conflict -> () | _ -> Alcotest.fail "expected unique constraint to survive widening");
  (match M.rollback ~steps:1 ~stdenv config all with Error (M.Irreversible _) -> ()
   | _ -> Alcotest.fail "expected lossless rollback preflight refusal");
  Alcotest.(check int) "irreversible ledger entry retained" 2 (count_applied (statuses stdenv config all));
  Alcotest.(check (list (pair int64 (option int64)))) "wide value, legacy defaults and nulls"
    [Int64.of_int32 old_value,None; 7L,Some (Int64.of_int32 Int32.max_int); new_value,None]
    (app (fun session -> P.collect session (rows wide optional_new) ()));
  Alcotest.(check int) "same widening manifest is idempotent" 0 (List.length (get (M.up ~stdenv config all)));
  expect (M.Drift "20261203000002") (M.status ~stdenv config failed);
  sql env "UPDATE public.migration_notes SET quantity=8 WHERE quantity=7";
  sql env "INSERT INTO public.migration_notes DEFAULT VALUES; DO $$ BEGIN IF NOT EXISTS (SELECT FROM public.migration_notes WHERE quantity=7 AND spare IS NULL) THEN RAISE EXCEPTION 'default did not survive widening'; END IF; END $$")

let integer_narrowing () = with_case ~lock_timeout_ms:100 (fun env stdenv config ->
  let narrow = Query.column table "quantity" Sql_type.int32 in
  let wide = Query.column table "quantity" Sql_type.int64 in
  let opt32 = Query.column table "spare" (Sql_type.option Sql_type.int32) in
  let opt64 = Query.column table "spare" (Sql_type.option Sql_type.int64) in
  invalid (fun () -> ignore (Schema.narrow_integer wide ~to_:(Query.column other "quantity" Sql_type.int32)));
  let base = Migration.create ~version:"20261203000001" ~name:"integer_columns"
    ~up:[Schema.create_table table [Schema.id "id"; Schema.Default.column ~unique:true narrow 7l;
      Schema.column "spare" (Sql_type.option Sql_type.int32)]]
    ~down:(Some [Schema.drop_table table]) in
  let change = Migration.create ~version:"20261203000002" ~name:"widen_reversibly"
    ~up:[Schema.widen_integer narrow ~to_:wide; Schema.widen_optional_integer opt32 ~to_:opt64]
    ~down:(Some [Schema.Default.drop wide; Schema.narrow_integer wide ~to_:narrow;
      Schema.Default.set narrow 7l; Schema.narrow_optional_integer opt64 ~to_:opt32]) in
  let all = Migration.manifest [base;change] in
  ignore (get (M.up ~stdenv config all));
  sql env "INSERT INTO public.migration_notes(quantity,spare) VALUES (-2147483648,NULL), (2147483647,2147483648)";
  let refused () =
    (match M.rollback ~steps:1 ~stdenv config all with
     | Error (M.Database _) -> () | _ -> Alcotest.fail "expected guarded rollback refusal");
    Alcotest.(check int) "history retained" 2 (count_applied (statuses stdenv config all));
    sql env {|BEGIN;
      SET LOCAL ROLE framework_app;
      DO $$
      DECLARE observed bigint;
      BEGIN
        IF EXISTS (SELECT FROM public.migration_notes WHERE pg_typeof(quantity) <> 'bigint'::regtype
                   OR pg_typeof(spare) <> 'bigint'::regtype) THEN RAISE EXCEPTION 'partial rollback'; END IF;
        INSERT INTO public.migration_notes(spare) VALUES (NULL) RETURNING quantity INTO observed;
        IF observed IS DISTINCT FROM 7 THEN RAISE EXCEPTION 'default changed on rollback refusal'; END IF;
      END $$;
      ROLLBACK;|} in
  refused ();
  sql env "UPDATE public.migration_notes SET spare=-2147483649 WHERE spare IS NOT NULL";
  refused ();
  sql env "UPDATE public.migration_notes SET spare=-2147483648 WHERE spare IS NOT NULL";
  sql env "ALTER TABLE public.migration_notes ALTER COLUMN spare SET DEFAULT 17";
  refused ();
  sql env "ALTER TABLE public.migration_notes ALTER COLUMN spare SET DEFAULT 2147483648";
  refused ();
  sql env "ALTER TABLE public.migration_notes ALTER COLUMN spare DROP DEFAULT";
  let runtime = dbget (P.Config.runtime ~uri:(Sys.getenv "FRAMEWORK_TEST_APP_URI") ()) in
  let wide_rows = Query.select table ~params:Sql_type.unit (Query.field wide)
    ~where:Query.all ~order_by:[Query.asc wide] ~limit:4 in
  dbget (P.with_connection ~stdenv runtime (fun session ->
    P.transaction session (fun () ->
      let before = dbget (P.collect session wide_rows ()) in
      expect (M.Database Error.Timeout) (M.rollback ~steps:1 ~stdenv config all);
      Alcotest.(check (list int64)) "reader retains original values" before
        (dbget (P.collect session wide_rows ()));
      Ok ())));
  Alcotest.(check int) "lock timeout retains history" 2 (count_applied (statuses stdenv config all));
  ignore (get (M.rollback ~steps:1 ~stdenv config all));
  Alcotest.(check int) "successful rollback recorded" 1 (count_applied (statuses stdenv config all));
  sql env "DO $$ BEGIN IF (SELECT pg_typeof(quantity) = 'integer'::regtype AND pg_typeof(spare) = 'integer'::regtype FROM public.migration_notes WHERE id=1) IS DISTINCT FROM true THEN RAISE EXCEPTION 'physical column types did not narrow'; END IF; END $$";
  sql env "INSERT INTO public.migration_notes DEFAULT VALUES";
  let id = Query.column table "id" Sql_type.int64 in
  let rows = Query.select table ~params:Sql_type.unit (Query.pair (Query.field narrow) (Query.field opt32))
    ~where:Query.all ~order_by:[Query.asc id] ~limit:4 in
  Alcotest.(check (list (pair int32 (option int32)))) "stored rows, defaults, boundaries and nulls"
    [Int32.min_int,None; Int32.max_int,Some Int32.min_int; 7l,None]
    (dbget (P.with_connection ~stdenv runtime (fun session -> P.collect session rows ()))))

let composite_unique () = with_case (fun env stdenv config ->
  let module U = Schema.Unique in
  let project = Query.column table "project" Sql_type.int64 in
  let tag = Query.column table "tag" (Sql_type.option (Sql_type.text ())) in
  let named ?nulls () = U.make ?nulls ~name:"project_tag_key" project [U.Field tag] in
  invalid (fun () -> ignore (U.make ~name:"duplicate_field" project [U.Field project]));
  invalid (fun () -> ignore (U.make ~name:"mixed_tables" tag [U.Field (Query.column other "project" Sql_type.int64)]));
  let base = Migration.create ~version:"20261203000001" ~name:"project_tags"
    ~up:[Schema.create_table table [Schema.id "id"; Schema.column "project" Sql_type.int64;
      Schema.column "tag" (Sql_type.option (Sql_type.text ()))]] ~down:(Some [Schema.drop_table table]) in
  let manifest key = Migration.manifest [base; Migration.create ~version:"20261203000002"
    ~name:"require_unique_tag" ~up:[U.add key] ~down:(Some [U.drop key])] in
  let standard = manifest (named ()) and strict = manifest (named ~nulls:`Not_distinct ()) in
  ignore (get (M.up ~stdenv config (Migration.manifest [base])));
  let app command = sql env ("SET ROLE framework_app; " ^ command) in
  app "INSERT INTO public.migration_notes(project,tag) VALUES (1,'a'),(1,'a'),(2,'a'),(1,NULL),(1,NULL)";
  expect (M.Database Error.Conflict) (M.up ~stdenv config standard);
  Alcotest.(check int) "duplicate prevented installation" 1 (count_applied (statuses stdenv config standard));
  app "DELETE FROM public.migration_notes WHERE id=2";
  ignore (get (M.up ~stdenv config standard));
  app "DO $$ BEGIN BEGIN INSERT INTO public.migration_notes(project,tag) VALUES (1,'a'); RAISE EXCEPTION 'expected duplicate refusal'; EXCEPTION WHEN unique_violation THEN NULL; END; END $$";
  ignore (get (M.rollback ~steps:1 ~stdenv config standard));
  expect (M.Database Error.Conflict) (M.up ~stdenv config strict);
  app "DELETE FROM public.migration_notes WHERE id=5";
  ignore (get (M.up ~stdenv config strict));
  app "DO $$ BEGIN BEGIN INSERT INTO public.migration_notes(project,tag) VALUES (1,NULL); RAISE EXCEPTION 'expected duplicate null refusal'; EXCEPTION WHEN unique_violation THEN NULL; END; END $$";
  ignore (get (M.rollback ~steps:1 ~stdenv config strict));
  app "INSERT INTO public.migration_notes(project,tag) VALUES (1,NULL),(1,'a')")

let owner_scoped () = with_case (fun env stdenv config ->
  let module O = Schema.Owner_scoped in
  let accounts = Query.table "fw_accounts" in
  invalid (fun () -> ignore (O.create table [Schema.column "owner_id" Sql_type.int64]));
  invalid (fun () -> ignore (O.create ~belongs_to:["link", table] ~optional:["link", table] other []));
  invalid (fun () -> ignore (O.create ~belongs_to:["bad-name", table] other []));
  let up = Schema.create_table accounts [Schema.id "id"] ::
    (O.create table [] @ O.create ~belongs_to:["parent_id", table]
      ~optional:["fallback_id", table] other []) in
  let manifest = Migration.manifest [Migration.create ~version:"20261203000001"
    ~name:"owned_tables" ~up ~down:(Some (List.map Schema.drop_table [other; table; accounts]))] in
  ignore (get (M.up ~stdenv config manifest));
  sql env "SET ROLE framework_app; INSERT INTO public.fw_accounts DEFAULT VALUES;
    INSERT INTO public.fw_accounts DEFAULT VALUES;
    INSERT INTO public.migration_notes(owner_id) VALUES (1),(2);
    INSERT INTO public.migration_other(owner_id,parent_id,fallback_id) VALUES (1,1,NULL),(2,2,2)";
  List.iter (fun statement ->
    sql env ("SET ROLE framework_app; DO $$ BEGIN " ^ statement ^
      "; RAISE EXCEPTION 'expected ownership violation'; EXCEPTION WHEN foreign_key_violation THEN NULL; END $$"))
    ["INSERT INTO public.migration_notes(owner_id) VALUES (3)";
     "INSERT INTO public.migration_other(owner_id,parent_id) VALUES (2,1)";
     "UPDATE public.migration_other SET fallback_id=2 WHERE id=1";
     "UPDATE public.migration_other SET parent_id=2 WHERE id=1";
     "UPDATE public.migration_other SET owner_id=2 WHERE id=1";
     "UPDATE public.migration_notes SET owner_id=2 WHERE id=1";
     "DELETE FROM public.migration_notes WHERE id=1"];
  let parent = Query.column other "parent_id" Sql_type.int64 in
  let fallback = Query.column other "fallback_id" (Sql_type.option Sql_type.int64) in
  invalid (fun () -> ignore (O.insert (O.owner_id other)));
  invalid (fun () -> ignore (O.insert_pair parent (O.row_id table)));
  invalid (fun () -> ignore (O.insert_pair parent parent));
  invalid (fun () -> ignore (O.compare_and_set (O.owner_id other)));
  invalid (fun () -> ignore (O.find table (Query.field parent)));
  let runtime = dbget (P.Config.runtime ~uri:(Sys.getenv "FRAMEWORK_TEST_APP_URI") ()) in
  dbget (P.with_connection ~stdenv runtime (fun session ->
    let find = O.find other (Query.field fallback) in
    let change = O.compare_and_set fallback in
    let run args = dbget (P.exec session change args) in
    Alcotest.(check int64) "scoped count" 1L (dbget (P.find session (O.count other) 1L));
    Alcotest.(check (list (pair int64 int64))) "ordered scoped list" [1L,1L]
      (dbget (P.collect session (O.select other (Query.field parent) ~limit:5) 1L));
    Alcotest.(check (option (option int64))) "other owner hidden" None
      (dbget (P.find_opt session find (2L,1L)));
    Alcotest.(check (option (option int64))) "own null" (Some None)
      (dbget (P.find_opt session find (1L,1L)));
    Alcotest.(check int) "cross-owner update" 0 (run ((2L,1L),(None,Some 1L)));
    Alcotest.(check int) "first update" 1 (run ((1L,1L),(None,Some 1L)));
    Alcotest.(check int) "stale update" 0 (run ((1L,1L),(None,Some 1L)));
    let id = dbget (P.find session (O.insert parent) (1L,1L)) in
    let second = dbget (P.find session (O.insert_pair parent fallback) (2L,(2L,Some 2L))) in
    Alcotest.(check (option (option int64))) "one field" (Some None)
      (dbget (P.find_opt session find (1L,id)));
    Alcotest.(check (option (option int64))) "two fields" (Some (Some 2L))
      (dbget (P.find_opt session find (2L,second)));
    Ok ()));
  ignore (get (M.rollback ~stdenv config manifest)))

let composite_reference () = with_case (fun env stdenv config ->
  let module F = Schema.Foreign_key in
  let label = Sql_type.text ~max_bytes:12 () in
  let project = Query.column table "project" Sql_type.int64 and key = Query.column table "label" label in
  let owner = Query.column other "owner" Sql_type.int64 and tag = Query.column other "tag" (Sql_type.option label) in
  let parent = Schema.Unique.make ~name:"project_label" project [Field key] in
  let first_part = F.pair owner ~parent:project and second_part = F.optional_child tag ~parent:key in
  let named first rest = F.composite ~name:"owner_label_fk" ~parent first rest in
  let reference = named first_part [second_part] in
  invalid (fun () -> ignore (named second_part [first_part]));
  invalid (fun () -> ignore (named first_part []));
  invalid (fun () -> ignore (named first_part [F.pair key ~parent:key]));
  invalid (fun () -> ignore (F.optional_child tag ~parent:(Query.column table "label" (Sql_type.text ()))));
  let begin_schema = Migration.create ~version:"20261203000001" ~name:"project_labels"
    ~up:[Schema.create_table table [Schema.column "project" Sql_type.int64; Schema.column "label" label];
      Schema.Unique.add parent; Schema.create_table other [Schema.column "owner" Sql_type.int64;
      Schema.column "tag" (Sql_type.option label)]] ~down:None in
  let install = Migration.create ~version:"20261203000002" ~name:"install_owner_label"
    ~up:[F.add ~validation:`After_backfill reference] ~down:(Some [F.drop reference]) in
  let validate = Migration.create ~version:"20261203000003" ~name:"validate_owner_label"
    ~up:[F.validate reference] ~down:None in
  let run migrations = M.up ~stdenv config (Migration.manifest migrations) in
  let app q = sql env ("SET ROLE framework_app; " ^ q) in
  ignore (get (run [begin_schema]));
  app "INSERT INTO public.migration_notes VALUES (1,'blue'),(2,'red'); INSERT INTO public.migration_other VALUES (1,'red'),(3,NULL)";
  ignore (get (run [begin_schema;install]));
  app "DO $$ BEGIN BEGIN INSERT INTO public.migration_other VALUES (2,'blue'); RAISE EXCEPTION 'expected composite rejection'; EXCEPTION WHEN foreign_key_violation THEN NULL; END; END $$";
  expect (M.Database Error.Conflict) (run [begin_schema;install;validate]);
  app "UPDATE public.migration_other SET tag='blue' WHERE owner=1";
  ignore (get (run [begin_schema;install;validate]));
  app "DO $$ DECLARE rejected_name text; BEGIN BEGIN DELETE FROM public.migration_notes WHERE project=1; RAISE EXCEPTION 'expected restricted delete'; EXCEPTION WHEN foreign_key_violation OR restrict_violation THEN GET STACKED DIAGNOSTICS rejected_name = CONSTRAINT_NAME; IF rejected_name IS DISTINCT FROM 'owner_label_fk' THEN RAISE; END IF; END; END $$")

let staged_foreign_keys () = with_case ~lock_timeout_ms:100 (fun env stdenv config ->
  let parent_id = Query.Key.identity (Query.column table "id" Sql_type.int64) in
  let owner = Query.column other "owner" (Sql_type.option Sql_type.int64) in
  let module F = Schema.Foreign_key in
  let fk = F.optional ~name:"other_owner_fk" owner ~parent:parent_id in
  let version suffix = "2026120300000" ^ suffix in
  let child = Migration.create ~version:(version "2") ~name:"children"
    ~up:[Schema.create_table other [Schema.id "id"; Schema.column "owner" (Sql_type.option Sql_type.int64)]]
    ~down:(Some [Schema.drop_table other]) in
  let add action = Migration.create ~version:(version "3") ~name:"add_owner_fk"
    ~up:[action] ~down:(Some [F.drop fk]) in
  let validate = Migration.create ~version:(version "4") ~name:"validate_owner_fk"
    ~up:[F.validate fk] ~down:None in
  let initial = [first ();child] in
  let apply steps = M.up ~stdenv config (Migration.manifest steps) in
  let insert_owner = Query.insert other ~params:(Sql_type.scalar (Sql_type.option Sql_type.int64))
    [Query.set owner (Query.param (Sql_type.option Sql_type.int64))]
    ~returning:(Query.field (Query.column other "id" Sql_type.int64)) in
  let with_writer value while_uncommitted = Storage_ddl_fixture.with_runtime stdenv (fun session ->
    dbget (P.transaction session (fun () ->
      ignore (dbget (P.find session insert_owner value));
      while_uncommitted ();
      Ok ()))) in
  let installed = initial @ [add (F.add ~validation:`After_backfill fk)] in
  let all = installed @ [validate] in
  let refused steps = match apply steps with
    | Error (M.Database _) -> () | _ -> Alcotest.fail "expected existing orphan to prevent validation" in
  ignore (get (apply initial));
  sql env "INSERT INTO public.migration_other(owner) VALUES (1), (NULL)";
  refused (initial @ [add (F.add fk)]);
  with_writer None (fun () -> expect (M.Database Error.Timeout) (apply installed));
  Alcotest.(check int) "blocked install kept migration pending" 2
    (count_applied (statuses stdenv config (Migration.manifest installed)));
  ignore (get (apply installed));
  ignore (get (M.rollback ~steps:1 ~stdenv config (Migration.manifest installed)));
  sql env "INSERT INTO public.migration_other(owner) VALUES (1)";
  ignore (get (apply installed));
  let validated () = Storage_ddl_fixture.catalog_bool stdenv config
    "SELECT convalidated FROM pg_constraint WHERE conrelid='public.migration_other'::regclass AND conname='other_owner_fk'" in
  Alcotest.(check bool) "existing rows await validation" false (validated ());
  sql env "DO $$ BEGIN BEGIN INSERT INTO public.migration_other(owner) VALUES (2); RAISE EXCEPTION 'missing constraint'; EXCEPTION WHEN foreign_key_violation THEN NULL; END; END $$";
  refused all;
  Alcotest.(check int) "validation failure keeps installed constraint" 3
    (count_applied (statuses stdenv config (Migration.manifest all)));
  sql env "INSERT INTO public.migration_notes(body) VALUES ('owner')";
  with_writer (Some 1L) (fun () ->
    Alcotest.(check int) "validation finished with an open writer" 1 (List.length (get (apply all))));
  Alcotest.(check bool) "concurrent writer committed" true (Storage_ddl_fixture.catalog_bool stdenv config
    "SELECT count(*)=3 FROM public.migration_other WHERE owner=1");
  Alcotest.(check bool) "historical rows validated" true (validated ()))

let maximum_history () = with_case (fun env stdenv config ->
  let clock = Eio.Stdenv.mono_clock env in
  let timed label run =
    let started = Eio.Time.Mono.now clock in
    let result = run () in
    let seconds = Mtime.Span.to_float_ns (Mtime.span started (Eio.Time.Mono.now clock)) /. 1e9 in
    Printf.printf "%s took %.3fs\n%!" label seconds;
    Alcotest.(check bool) (label ^ " within 45 seconds") true (seconds < 45.);
    result in
  let base = first () in
  let entries = base :: List.init 1023 (fun index ->
    let source,target = if index mod 2 = 0 then table,other else other,table in
    Migration.create ~version:(Printf.sprintf "20261203%06d" (index + 2)) ~name:"rename_notes"
      ~up:[Schema.rename_table source ~to_:target] ~down:(Some [Schema.rename_table target ~to_:source])) in
  let manifest = Migration.manifest entries in
  let prefix = Migration.manifest (List.take 1023 entries) in
  let applied = timed "1023 migration apply" (fun () -> get (M.up ~stdenv config prefix)) in
  Alcotest.(check int) "first batch" 1023 (List.length applied);
  let last_version = Migration.version (List.hd (List.rev entries)) in
  let verify final_state =
    let rows = statuses stdenv config manifest in
    Alcotest.(check bool) "each version, checksum and batch in order" true
      (List.for_all2 (fun (row:M.status) entry ->
        let expected = if row.version = last_version then final_state else M.Applied 1 in
        row.version = Migration.version entry && row.checksum = Migration.checksum entry && row.state = expected)
        rows entries) in
  verify M.Pending;
  Alcotest.(check int) "one pending rename" 1 (List.length (get (M.up ~stdenv config manifest)));
  verify (M.Applied 2);
  let rollback = get (M.pretend ~stdenv config manifest (Rollback (Some 1024))) in
  Alcotest.(check bool) "all 1024 rollback steps in reverse order" true
    (List.map (fun (s:M.step) -> s.version) rollback = List.rev_map Migration.version entries);
  let removed = timed "1024 migration rollback" (fun () ->
    get (M.rollback ~steps:1024 ~stdenv config manifest)) in
  Alcotest.(check int) "maximum rollback count" 1024 (List.length removed);
  Alcotest.(check bool) "all entries are pending" true
    (List.for_all (fun (row:M.status) -> row.state = M.Pending) (statuses stdenv config manifest)))

let history () = with_case (fun env stdenv config ->
  let all = Migration.manifest [first (); second ()] in
  ignore (get (M.up ~stdenv config all));
  expect (M.Unknown "20261203000002") (M.up ~stdenv config (Migration.manifest [first ()]));
  expect (M.Drift "20261203000002") (M.rollback ~stdenv config (Migration.manifest [first (); second ~down:None ()]));
  sql env "DELETE FROM framework_internal.framework_migrations WHERE version='20261203000001'";
  expect M.History_order (M.up ~stdenv config all))
let guarded_rollback () = with_case (fun _ stdenv config ->
  let expected = second () in
  let manifest = Migration.manifest [first (); expected] in
  let apply operation = M.execute ~stdenv config manifest operation in
  let guard target = M.Rollback_version target in
  expect M.Rollback_target_changed (apply (guard expected));
  ignore (get (apply Apply));
  expect M.Rollback_target_changed (apply (guard (first ())));
  expect M.Rollback_target_changed (apply (guard (second ~down:None ())));
  let preview = get (M.pretend ~stdenv config manifest (guard expected)) in
  Alcotest.(check (list string)) "guarded preview agrees with execution"
    (List.map (fun (step : M.step) -> step.version) preview)
    (List.map (fun (step : M.step) -> step.version) (get (apply (guard expected))));
  expect M.Rollback_target_changed (apply (guard expected));
  Alcotest.(check int) "stale target preserves prior version" 1
    (count_applied (statuses stdenv config manifest)))

let first_batch () = with_case (fun env stdenv config ->
  ignore (get (M.up ~stdenv config (Migration.manifest [first ()])));
  sql env {|
UPDATE framework_internal.framework_migrations SET batch=2;
CREATE FUNCTION public.reject_ledger_initialization() RETURNS event_trigger LANGUAGE plpgsql AS $$
BEGIN RAISE EXCEPTION 'unexpected ledger initialization'; END;
$$;
CREATE EVENT TRIGGER reject_ledger_initialization ON ddl_command_start
 WHEN TAG IN ('CREATE SCHEMA') EXECUTE FUNCTION public.reject_ledger_initialization()
|};
  Fun.protect ~finally:(fun () -> sql env "DROP EVENT TRIGGER reject_ledger_initialization")
    (fun () -> expect M.History_order (M.up ~stdenv config (Migration.manifest [first (); second ()]))))
let batch_gap () = with_case (fun env stdenv config ->
  let manifest = Migration.manifest [first (); second ()] in
  ignore (get (M.up ~stdenv config manifest));
  sql env "UPDATE framework_internal.framework_migrations SET batch=3 WHERE version='20261203000002'";
  expect M.History_order (M.pretend ~stdenv config manifest (Rollback None)))
let irreversible () = with_case (fun _ stdenv config ->
  let all = Migration.manifest [first (); second ~down:None (); third ()] in
  ignore (get (M.up ~stdenv config all));
  expect (M.Irreversible "20261203000002") (M.rollback ~stdenv config all);
  Alcotest.(check int) "preflight prevents partial rollback" 3 (count_applied (statuses stdenv config all)))
let ddl_failure () = with_case (fun _ stdenv config ->
  let bad = Migration.create ~version:"20261203000002" ~name:"bad"
    ~up:[Schema.create_table other [Schema.id "id"]; Schema.create_table other [Schema.id "id"]] ~down:None in
  (match M.up ~stdenv config (Migration.manifest [bad]) with
   | Error (M.Database _) -> ()
   | _ -> Alcotest.fail "first DDL must fail");
  Alcotest.(check bool) "initialization rolled back with first DDL" true
    (Storage_ddl_fixture.catalog_bool stdenv config "SELECT to_regnamespace('framework_internal') IS NULL");
  let manifest = Migration.manifest [first (); bad] in
  (match M.up ~stdenv config manifest with Error (M.Database _) -> () | _ -> Alcotest.fail "DDL must fail");
  Alcotest.(check int) "previous migration committed" 1 (count_applied (statuses stdenv config manifest));
  (* If failed DDL leaked a table, this would fail. *)
  ignore (get (M.up ~stdenv config (Migration.manifest [first (); third ()]))))
let locking () = with_case ~lock_timeout_ms:100 (fun _ stdenv config ->
  let all = Migration.manifest [first (); second ()] in
  let req = Caqti.Template.Request.create Direct
    (Caqti.Template.Row_type.unit, Caqti.Template.Row_type.bool, Caqti.Template.Row_mult.one)
    (fun _ -> Caqti.Template.Query.lit "SELECT true FROM pg_catalog.pg_advisory_lock(18522069, 1)") in
  ignore (dbget (P.with_connection ~stdenv config (fun s ->
    ignore (dbget (P.Adapter.find s req ()));
    expect (M.Database Error.Timeout) (M.up ~stdenv config all); Ok ())));
  (* A second legitimate runner waits while its peer applies the manifest. *)
  let config = migration_config () in
  Eio.Fiber.both (fun () -> ignore (get (M.up ~stdenv config all)))
    (fun () -> ignore (get (M.up ~stdenv config all)));
  Alcotest.(check int) "one history entry per migration" 2 (count_applied (statuses stdenv config all)))
let ledger_command session sql =
  let request = Caqti.Template.Request.create Direct
    (Caqti.Template.Row_type.unit, Caqti.Template.Row_type.unit, Caqti.Template.Row_mult.zero)
    (fun _ -> Caqti.Template.Query.lit sql) in
  dbget (P.Adapter.exec session request ())

let race_ledger_owner env stdenv config ~maintenance run =
  let waiting = Caqti.Template.Request.create Direct
    (Caqti.Template.Row_type.unit, Caqti.Template.Row_type.bool, Caqti.Template.Row_mult.one)
    (fun _ -> Caqti.Template.Query.lit {|
      SELECT EXISTS (SELECT FROM pg_catalog.pg_locks
        WHERE NOT granted AND locktype='relation' AND relation IN (
          'framework_internal.framework_migrations'::regclass, 'public.migration_notes'::regclass))
    |}) in
  let owner_ready, signal_owner = Eio.Promise.create () in
  let clock = Eio.Stdenv.clock env in
  let _, result = Eio.Fiber.pair
    (fun () -> dbget (P.with_connection ~stdenv config (fun session ->
      P.transaction session (fun () ->
        (* This also blocks the old implementation at application DDL,
           so owner commit is synchronized with either implementation. *)
        ledger_command session "LOCK TABLE public.migration_notes IN ROW EXCLUSIVE MODE";
        ledger_command session maintenance;
        Eio.Promise.resolve signal_owner ();
        Eio.Time.with_timeout_exn clock 1. (fun () ->
          while not (dbget (P.Adapter.find session waiting ())) do
            Eio.Time.sleep clock 0.01
          done);
        Ok ()))))
    (fun () -> Eio.Promise.await owner_ready; run ()) in
  result

let ledger_maintenance_race () =
  List.iter (fun assignments -> with_case (fun env stdenv _ ->
    let config = migration_config ~lock_timeout_ms:1500 () in
    let initial = Migration.manifest [first ()] in
    let manifest = Migration.manifest [first (); second ()] in
    ignore (get (M.up ~stdenv config initial));
    ignore (get (M.up ~stdenv config manifest));
    let maintenance = "UPDATE framework_internal.framework_migrations SET " ^ assignments ^
        " WHERE version='20261203000002'" in
    expect M.Rollback_target_changed (race_ledger_owner env stdenv config ~maintenance (fun () ->
      M.rollback ~steps:1 ~stdenv config manifest));
    Alcotest.(check bool) "schema change was never applied" true
      (Storage_ddl_fixture.catalog_bool stdenv config "SELECT to_regclass('public.notes_body_index') IS NOT NULL");
    Alcotest.(check int) "both ledger rows remain" 2 (count_applied (statuses stdenv config manifest))))
    ["batch=1"; "position=DEFAULT"]

let ledger_apply_race () = with_case (fun env stdenv _ ->
  let config = migration_config ~lock_timeout_ms:1500 () in
  let manifest = Migration.manifest [first (); second ()] in
  ignore (get (M.up ~stdenv config (Migration.manifest [first ()])));
  let apply () = M.up ~stdenv config manifest in
  expect M.Apply_target_changed (race_ledger_owner env stdenv config
    ~maintenance:"UPDATE framework_internal.framework_migrations SET position=DEFAULT" apply);
  expect M.Unsafe_ledger (race_ledger_owner env stdenv config ~maintenance:{|
    CREATE TRIGGER history_update BEFORE UPDATE ON framework_internal.framework_migrations
      FOR EACH ROW EXECUTE FUNCTION pg_catalog.suppress_redundant_updates_trigger()
  |} apply);
  sql env "DROP TRIGGER history_update ON framework_internal.framework_migrations";
  dbget (P.with_connection ~stdenv config (fun session ->
    P.transaction session (fun () ->
      ledger_command session "LOCK TABLE framework_internal.framework_migrations IN ROW EXCLUSIVE MODE";
      expect (M.Database Error.Timeout)
        (M.up ~stdenv (migration_config ~lock_timeout_ms:100 ()) manifest);
      Ok ())));
  Alcotest.(check bool) "index was never installed" true
    (Storage_ddl_fixture.catalog_bool stdenv config "SELECT to_regclass('public.notes_body_index') IS NULL");
  Alcotest.(check int) "initial ledger row retained" 1 (count_applied (statuses stdenv config manifest));
  ignore (get (apply ())))

let ledger_permissions () = with_case (fun _ stdenv config ->
  ignore (get (M.up ~stdenv config (Migration.manifest [first ()])));
  let runtime = dbget (P.Config.runtime ~uri:(Sys.getenv "FRAMEWORK_TEST_APP_URI") ()) in
  ignore (dbget (P.with_connection ~stdenv runtime (fun _ -> Ok ()))) )
let unsafe_ledger () = with_case (fun env stdenv config ->
  let manifest = Migration.manifest [first ()] in
  ignore (get (M.up ~stdenv config manifest));
  sql env "GRANT USAGE ON SCHEMA framework_internal TO framework_app";
  expect M.Unsafe_ledger (M.up ~stdenv config manifest);
  let runtime = dbget (P.Config.runtime ~uri:(Sys.getenv "FRAMEWORK_TEST_APP_URI") ()) in
  (match P.with_connection ~stdenv runtime (fun _ -> Ok ()) with
   | Error Error.Unsafe_role -> () | _ -> Alcotest.fail "runtime must not access internal ledger");
  sql env "REVOKE USAGE ON SCHEMA framework_internal FROM framework_app")
let durable_ledger () = with_case (fun env stdenv config ->
  let manifest = Migration.manifest [first ()] in
  ignore (get (M.up ~stdenv config manifest));
  sql env "ALTER TABLE framework_internal.framework_migrations SET UNLOGGED";
  expect M.Unsafe_ledger (M.status ~stdenv config manifest);
  expect M.Unsafe_ledger (M.up ~stdenv config manifest);
  sql env "ALTER TABLE framework_internal.framework_migrations SET LOGGED";
  Alcotest.(check int) "restored durable ledger" 1 (count_applied (statuses stdenv config manifest)))
let standalone_ledger () = with_case (fun env stdenv config ->
  let manifest = Migration.manifest [first ()] in
  ignore (get (M.up ~stdenv config manifest));
  let check original restore =
    sql env original;
    expect M.Unsafe_ledger (M.status ~stdenv config manifest);
    expect M.Unsafe_ledger (M.rollback ~stdenv config manifest);
    sql env restore;
    Alcotest.(check int) "original migration retained" 1 (count_applied (statuses stdenv config manifest)) in
  check "ALTER TABLE framework_internal.framework_migrations ENABLE ROW LEVEL SECURITY"
    "ALTER TABLE framework_internal.framework_migrations DISABLE ROW LEVEL SECURITY";
  check "CREATE TABLE framework_internal.history_child () INHERITS (framework_internal.framework_migrations)"
    "DROP TABLE framework_internal.history_child";
  check "CREATE RULE history_event AS ON INSERT TO framework_internal.framework_migrations DO ALSO NOTIFY history_event"
    "DROP RULE history_event ON framework_internal.framework_migrations";
  check "CREATE TRIGGER history_update BEFORE UPDATE ON framework_internal.framework_migrations FOR EACH ROW EXECUTE FUNCTION pg_catalog.suppress_redundant_updates_trigger()"
    "DROP TRIGGER history_update ON framework_internal.framework_migrations";
  check "CREATE TABLE framework_internal.history_reference (v varchar(14) REFERENCES framework_internal.framework_migrations(version))"
    "DROP TABLE framework_internal.history_reference";
  check "ALTER TABLE framework_internal.framework_migrations DROP CONSTRAINT framework_migrations_position_key"
    "ALTER TABLE framework_internal.framework_migrations ADD UNIQUE (position)";
  check "ALTER TABLE framework_internal.framework_migrations ALTER COLUMN checksum TYPE varchar(65)"
    "ALTER TABLE framework_internal.framework_migrations ALTER COLUMN checksum TYPE varchar(64)")
let increasing_ledger_position () = with_case (fun env stdenv config ->
  ignore (get (M.up ~stdenv config (Migration.manifest [first ()])));
  sql env "ALTER TABLE framework_internal.framework_migrations ALTER COLUMN position RESTART WITH 50";
  ignore (get (M.up ~stdenv config (Migration.manifest [first (); second ()])));
  sql env "ALTER TABLE framework_internal.framework_migrations ALTER COLUMN position RESTART WITH 2";
  let manifest = Migration.manifest [first (); second (); third ()] in
  (match M.up ~stdenv config manifest with
   | Error (M.Database Error.Invalid_data) -> ()
   | _ -> Alcotest.fail "a new history row must follow the applied prefix");
  Alcotest.(check int) "last migration still pending" 2 (count_applied (statuses stdenv config manifest));
  sql env "ALTER TABLE framework_internal.framework_migrations ALTER COLUMN position RESTART WITH 51";
  ignore (get (M.up ~stdenv config manifest));
  Alcotest.(check int) "schema and history recovered together" 3 (count_applied (statuses stdenv config manifest)))
let unsafe_ledger_column () = with_case (fun env stdenv config ->
  let manifest = Migration.manifest [first ()] in
  ignore (get (M.up ~stdenv config manifest));
  sql env "GRANT UPDATE (batch) ON framework_internal.framework_migrations TO framework_app";
  expect M.Unsafe_ledger (M.status ~stdenv config manifest))
let unsafe_ledger_sequence () = with_case (fun env stdenv config ->
  let manifest = Migration.manifest [first ()] in
  ignore (get (M.up ~stdenv config manifest));
  sql env {|
ALTER SEQUENCE framework_internal.framework_migrations_position_seq RENAME TO ledger_positions;
GRANT USAGE ON SEQUENCE framework_internal.ledger_positions TO PUBLIC
|};
  expect M.Unsafe_ledger (M.status ~stdenv config manifest))
let legacy_owner () = with_case (fun _ stdenv config ->
  let children = Query.table "children" in
  let owner = Query.column children "owner" Sql_type.int64 in
  let definition = Migration.create ~version:"20261204000001" ~name:"legacy_owner"
      ~up:[Schema.create_table children [Schema.column "owner" Sql_type.int64]] ~down:None in
  ignore (get (M.up ~stdenv config (Migration.manifest [definition])));
  let runtime = dbget (P.Config.runtime ~uri:(Sys.getenv "FRAMEWORK_TEST_APP_URI") ()) in
  let insert = Query.insert children ~params:(Sql_type.scalar Sql_type.int64)
      [Query.set owner (Query.param Sql_type.int64)] ~returning:(Query.field owner) in
  match P.with_connection ~stdenv runtime (fun s -> P.find s insert 42L) with
  | Ok n -> Alcotest.(check int64) "legacy integer stores any owner" 42L n
  | Error e -> Alcotest.fail (Error.message e))
let explicit_isolation () = with_case (fun _ stdenv config ->
  let level = Caqti.Template.Request.create Direct
    (Caqti.Template.Row_type.unit, Caqti.Template.Row_type.string, Caqti.Template.Row_mult.one)
    (fun _ -> Caqti.Template.Query.lit "SHOW transaction_isolation") in
  dbget (P.with_connection ~stdenv config (fun session ->
    let read () = P.Adapter.find session level () in
    let initial = dbget (read ()) in
    List.iter (fun (isolation, expected) ->
      let observed = dbget (P.transaction_at isolation session read) in
      Alcotest.(check string) "transaction isolation" expected observed;
      Alcotest.(check string) "isolation reset on commit" initial (dbget (read ())))
      [P.Read_committed, "read committed"; P.Repeatable_read, "repeatable read";
       P.Serializable, "serializable"];
    Ok ())))

let named_connections () = with_case (fun _ stdenv _ ->
  let module B = Connection_binding in
  let application = B.runtime ~name:"notes" ~setting:"NOTES_URL" in
  let migration = B.migration ~name:"schema" ~setting:"MIGRATION_URL" in
  let worker = B.local_runtime ~name:"worker" ~setting:"WORKER_URL" ~user:"framework_worker" in
  let catalog = dbget (B.catalog [worker; application]) in
  Alcotest.(check (list string)) "discovery exposes only names" ["notes"; "worker"] (B.names catalog);
  Alcotest.(check bool) "reader exception is redacted" true
    (B.resolve application ~read:(fun _ -> failwith "private-reader-marker") = Error B.Invalid);
  let trace = Printexc.get_callstack 4 in
  let combined cause = Eio.Exn.Multiple [Failure "reader", trace;
    Eio.Exn.Multiple [cause, trace], trace] in
  Alcotest.(check bool) "ordinary compound reader errors are redacted" true
    (B.resolve application ~read:(fun _ -> raise (combined Exit)) = Error B.Invalid);
  List.iter (fun cause ->
    let failure = combined cause in
    match B.resolve application ~read:(fun _ -> raise failure) with
    | exception raised when raised == failure -> ()
    | _ -> Alcotest.fail "reader suppressed or replaced a shutdown exception")
    [Eio.Cancel.Cancelled Exit; Sys.Break; Out_of_memory; Stack_overflow];
  let looked_up = Option.get (B.find catalog "notes") in
  let read key =
    match key with
    | "NOTES_URL" -> Some (Sys.getenv "FRAMEWORK_TEST_APP_URI")
    | "MIGRATION_URL" -> Some (Sys.getenv "FRAMEWORK_TEST_MIGRATION_URI")
    | _ -> Alcotest.fail "unrelated setting requested" in
  let table = Query.table "named_binding" in
  let config binding = match B.resolve ~read binding with
    | Ok c -> c | Error _ -> Alcotest.fail "binding failed" in
  dbget (P.with_connection ~stdenv (config migration) (fun s ->
    P.schema s (Schema.create_table table [Schema.id "id"])));
  dbget (P.with_connection ~stdenv (config looked_up) (fun s ->
    let ids = Query.select table ~params:Sql_type.unit (Query.field (Query.column table "id" Sql_type.int64))
      ~where:Query.all ~order_by:[] ~limit:1 in
    Result.map (Alcotest.(check (list int64)) "typed runtime read" []) (P.collect s ids ())));
  Alcotest.(check bool) "missing name" true (Option.is_none (B.find catalog "absent"));
  Alcotest.(check bool) "duplicate name" true
    (B.catalog [worker; B.runtime ~name:"worker" ~setting:"OTHER_URL"] = Error Error.Invalid_config);
  Alcotest.(check bool) "wrong configured login" true
    (B.resolve worker ~read:(fun _ -> Some (Sys.getenv "FRAMEWORK_TEST_APP_URI")) = Error B.Invalid);
  Alcotest.(check bool) "absent setting" true (B.resolve migration ~read:(fun _ -> None) = Error B.Missing))

let () = Alcotest.run "migrations" ["compiled manifest", [Alcotest.test_case "definition invariants" `Quick definitions];
  "real database", [
    Alcotest.test_case "named role-typed database bindings" `Quick named_connections;
    Alcotest.test_case "reversible table and column renames" `Quick renames;
    Alcotest.test_case "atomic multi-column expansion and contraction" `Quick multiple_columns;
    Alcotest.test_case "column removal respects dependent views" `Quick contract_column;
    Alcotest.test_case "rolling nullable expansion, backfill and contraction" `Quick rolling_nullability;
    Alcotest.test_case "guarded BIGINT narrowing" `Quick integer_narrowing;
    Alcotest.test_case "transactional INTEGER widening" `Quick integer_widening;
    Alcotest.test_case "named composite uniqueness and NULL treatment" `Quick composite_unique;
    Alcotest.test_case "automatic owner-scoped references" `Quick owner_scoped;
    Alcotest.test_case "typed composite parent reference through backfill" `Quick composite_reference;
    Alcotest.test_case "staged foreign key validation" `Quick staged_foreign_keys;
    Alcotest.test_case "explicit transaction isolation" `Quick explicit_isolation;
    Alcotest.test_case "plain int64 owner compatibility" `Quick legacy_owner;
    Alcotest.test_case "typed ownership and gate lifecycle" `Quick (fun () -> with_case Storage_ddl_fixture.lifecycle);
    Alcotest.test_case "failed static seed rolls back" `Quick (fun () -> with_case Storage_ddl_fixture.seed_failure);
    Alcotest.test_case "invalid stored time" `Quick (fun () -> with_case (Storage_ddl_fixture.invalid_storage sql));
    Alcotest.test_case "apply, status, preview and batch rollback" `Quick lifecycle;
    Alcotest.test_case "stepwise batches resume after a confirmed DDL refusal" `Quick stepwise_resume;
    Alcotest.test_case "guarded rollback uses the latest version and checksum" `Quick guarded_rollback;
    Alcotest.test_case "drift, unknown and missing history" `Quick history;
    Alcotest.test_case "maximum history status and rollback order" `Quick maximum_history;
    Alcotest.test_case "invalid first batch rejected before initialization" `Quick first_batch;
    Alcotest.test_case "skipped batch rejected" `Quick batch_gap;
    Alcotest.test_case "irreversible preflight" `Quick irreversible;
    Alcotest.test_case "transactional DDL failure" `Quick ddl_failure;
    Alcotest.test_case "advisory lock and competing runners" `Quick locking;
    Alcotest.test_case "owner maintenance invalidates reviewed rollback" `Quick ledger_maintenance_race;
    Alcotest.test_case "owner maintenance invalidates reviewed apply" `Quick ledger_apply_race;
    Alcotest.test_case "internal ledger does not escalate runtime" `Quick ledger_permissions;
    Alcotest.test_case "unsafe internal grants fail closed" `Quick unsafe_ledger;
    Alcotest.test_case "migration history requires durable storage" `Quick durable_ledger;
    Alcotest.test_case "history must remain a standalone table" `Quick standalone_ledger;
    Alcotest.test_case "history positions advance on each insert" `Quick increasing_ledger_position;
    Alcotest.test_case "non-owner ledger column grants rejected" `Quick unsafe_ledger_column;
    Alcotest.test_case "non-owner ledger identity sequence grants rejected" `Quick unsafe_ledger_sequence]]
