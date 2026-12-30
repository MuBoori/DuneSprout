open Framework_db
open Framework_migrate
module P = Postgres
module M = Migrator

let get = function Ok x -> x | Error e -> Alcotest.fail (Error.message e)
let migrated = function Ok x -> x | Error e -> Alcotest.fail (M.message e)
let conflict = function
  | Error Error.Conflict -> ()
  | Error e -> Alcotest.fail (Error.message e)
  | Ok _ -> Alcotest.fail "expected constraint conflict"

let gates = Query.table "gates"
let children = Query.table "children"
let gate = Query.column gates "gate" Sql_type.int64
let floor = Query.column gates "floor" Db_time.scalar
let parent = Query.Key.unique gate
let child = Query.column children "id" Sql_type.int64
let owner = Query.column children "owner" Sql_type.int64
let maybe_owner = Query.column children "maybe_owner" (Sql_type.option Sql_type.int64)
let recorded = Query.column children "recorded" Db_time.scalar
let index = "children_owner_idx"
let optional_index = "children_maybe_owner_idx"
let version = "20261204000002"

let migration ?(initial = Some `Epoch) ?(seed = 1L) ?(target = parent) () =
  Migration.create ~version ~name:"ownership"
    ~up:[Schema.create_table gates [Schema.key_column parent; Schema.time_column ?initial floor];
         Schema.seed_int64_row gates [gate, seed];
         Schema.create_table children [Schema.key_column (Query.Key.unique child);
           Schema.reference owner ~parent:target; Schema.optional_reference maybe_owner ~parent;
           Schema.time_column recorded];
         Schema.create_index ~unique:true ~name:"children_recorded_idx" children ["recorded"];
         Schema.create_index ~name:index children ["owner"];
         Schema.create_index ~name:optional_index children ["maybe_owner"]]
    ~down:(Some [Schema.drop_index optional_index; Schema.drop_index index;
                 Schema.drop_table children; Schema.drop_table gates])

let catalog_bool stdenv config query =
  let request = Caqti.Template.Request.create Direct
      (Caqti.Template.Row_type.unit, Caqti.Template.Row_type.bool, Caqti.Template.Row_mult.one)
      (fun _ -> Caqti.Template.Query.lit query) in
  get (P.with_connection ~stdenv config (fun s -> P.Adapter.find s request ()))

let with_runtime stdenv f =
  let config = get (P.Config.runtime ~uri:(Sys.getenv "FRAMEWORK_TEST_APP_URI") ()) in
  get (P.with_connection ~stdenv config (fun session -> f session; Ok ()))

let verify_rows stdenv =
  let int = Sql_type.int64 and time = Db_time.scalar in
  let i = Sql_type.scalar int in
  let it = Sql_type.pair i (Sql_type.scalar time) in
  let find_gate = Query.find gates ~params:i (Query.pair (Query.field gate) (Query.field floor))
      ~where:(Query.equal gate (Query.param int)) in
  let child_params = Sql_type.pair i it in
  let assignments = [Query.set child (Query.left (Query.param int));
                     Query.set owner (Query.right i (Query.left (Query.param int)));
                     Query.set recorded (Query.right i (Query.right i (Query.param time)))] in
  let insert = Query.insert_if_absent children ~conflict:(Query.Key.unique child) ~params:child_params
      assignments ~returning:(Query.pair (Query.field child) (Query.field maybe_owner)) in
  let due = Query.select children ~params:(Sql_type.scalar time) (Query.field recorded)
      ~where:(Query.at_or_before recorded (Query.param time)) ~order_by:[] ~limit:10 in
  let incomplete = Query.insert children ~params:(Sql_type.pair i i)
      [Query.set child (Query.left (Query.param int)); Query.set owner (Query.right i (Query.param int))]
      ~returning:(Query.field child) in
  let change column scalar =
    Query.update children ~params:(Sql_type.scalar scalar)
      [Query.set column (Query.param scalar)] ~where:Query.all in
  let remove = Query.delete gates ~params:i ~where:(Query.equal gate (Query.param int)) in
  let instant = get (Db_time.of_epoch_ms 1234567890123L) in
  with_runtime stdenv (fun s ->
    (match get (P.find_opt s find_gate 1L) with
     | Some (key, value) ->
         Alcotest.(check (pair int64 int64)) "migration initialized gate" (1L, 0L)
           (key, Db_time.to_epoch_ms value)
     | None -> Alcotest.fail "missing seeded gate");
    Alcotest.(check (option (pair int64 (option int64)))) "valid child, unbound optional FK"
      (Some (2L, None)) (get (P.find_opt s insert (2L, (1L, instant))));
    Alcotest.(check bool) "target duplicate skipped" true (get (P.find_opt s insert (2L, (1L, instant))) = None);
    let before = get (Db_time.of_epoch_ms 1234567890122L) in
    Alcotest.(check int) "before the instant" 0 (List.length (get (P.collect s due before)));
    Alcotest.(check (list int64)) "inclusive bound" [Db_time.to_epoch_ms instant]
      (List.map Db_time.to_epoch_ms (get (P.collect s due instant))));
  (* Each rejected statement discards its database connection. *)
  let later = get (Db_time.add instant (get (Db_time.span_ms 1L))) in
  with_runtime stdenv (fun s -> conflict (P.find_opt s insert (3L, (42L, later))));
  with_runtime stdenv (fun s -> conflict (P.find_opt s insert (3L, (1L, instant))));
  with_runtime stdenv (fun s -> conflict (P.exec s remove 1L));
  with_runtime stdenv (fun s -> conflict (P.find s incomplete (4L, 1L)));
  with_runtime stdenv (fun s ->
    let bind = change maybe_owner (Sql_type.option int) in
    Alcotest.(check int) "optional FK can bind to parent" 1 (get (P.exec s bind (Some 1L)));
    conflict (P.exec s bind (Some 42L)));
  let unchecked_time = change (Query.column children "recorded" int) int in
  List.iter (fun bad -> with_runtime stdenv (fun s -> conflict (P.exec s unchecked_time bad)))
    [-1L; 253402300800000L]

let lifecycle _env stdenv config =
  let definition = migration () in
  let manifest = Migration.manifest [definition] in
  let up = List.map Schema.sql (Migration.up definition) in
  let pending () = match migrated (M.status ~stdenv config manifest) with
    | [{state = M.Pending; _}] -> () | _ -> Alcotest.fail "expected pending history" in
  pending ();
  (match migrated (M.pretend ~stdenv config manifest Apply) with
   | [step] -> Alcotest.(check (list string)) "preview SQL" up step.sql
   | _ -> Alcotest.fail "expected one preview step");
  pending ();
  Alcotest.(check bool) "preview created no ledger or gate" true (catalog_bool stdenv config
    "SELECT to_regclass('framework_internal.framework_migrations') IS NULL AND to_regclass('public.gates') IS NULL");
  (match migrated (M.up ~stdenv config manifest) with
   | [step] -> Alcotest.(check (list string)) "applied statements" up step.sql
   | _ -> Alcotest.fail "expected one applied step");
  verify_rows stdenv;
  Alcotest.(check bool) "each referencing index covers its exact foreign key" true
    (catalog_bool stdenv config
       {|SELECT count(*) = 2 FROM pg_catalog.pg_indexes
         WHERE schemaname='public' AND tablename='children' AND indexdef IN (
           'CREATE INDEX children_owner_idx ON public.children USING btree (owner)',
           'CREATE INDEX children_maybe_owner_idx ON public.children USING btree (maybe_owner)')|});
  Alcotest.(check bool) "both foreign keys restrict updates and deletes immediately" true
    (catalog_bool stdenv config
       "SELECT count(*) = 2 FROM pg_constraint WHERE conrelid='public.children'::regclass AND confrelid='public.gates'::regclass AND contype='f' AND confupdtype='r' AND confdeltype='r' AND NOT condeferrable");
  let changed_target = Query.Key.unique (Query.column (Query.table "other_parents") "gate" Sql_type.int64) in
  List.iter (fun changed ->
    match M.pretend ~stdenv config (Migration.manifest [changed]) Apply with
    | Error (M.Drift actual) -> Alcotest.(check string) "drift version" version actual
    | _ -> Alcotest.fail "definition change must cause drift")
    [migration ~initial:None (); migration ~seed:2L (); migration ~target:changed_target ()];
  ignore (migrated (M.rollback ~stdenv config manifest));
  pending ();
  Alcotest.(check bool) "down removed child and parent" true (catalog_bool stdenv config
    "SELECT to_regclass('public.gates') IS NULL AND to_regclass('public.children') IS NULL")

let seed_failure _env stdenv config =
  let manifest = Migration.manifest [migration ~initial:None ()] in
  (match M.up ~stdenv config manifest with
   | Error (M.Database Error.Conflict) -> ()
   | _ -> Alcotest.fail "omitting a required time must abort seed");
  (match migrated (M.status ~stdenv config manifest) with
   | [{state = M.Pending; _}] -> () | _ -> Alcotest.fail "failed seed recorded");
  Alcotest.(check bool) "seed failure rolled back table" true (catalog_bool stdenv config
    "SELECT to_regclass('public.gates') IS NULL")

let invalid_storage sql env stdenv config =
  (* A pre-existing table can contain values outside a newer repository declaration. *)
  let table = Query.table "unchecked_times" in
  let definition = Migration.create ~version ~name:"unchecked_times"
      ~up:[Schema.create_table table [Schema.column "n" Sql_type.int64; Schema.column "s" (Sql_type.text ())]]
      ~down:None in
  ignore (migrated (M.up ~stdenv config (Migration.manifest [definition])));
  sql env "INSERT INTO public.unchecked_times VALUES (253402300800000, repeat('9', 4096))";
  List.iter (fun name -> with_runtime stdenv (fun s ->
      let col = Query.column table name Db_time.scalar in
      match P.find_opt s (Query.find table ~params:Sql_type.unit (Query.field col) ~where:Query.all) () with
      | Error Error.Invalid_data -> ()
      | Error e -> Alcotest.fail (Error.message e)
      | Ok _ -> Alcotest.fail "invalid stored instant accepted")) ["n"; "s"]
