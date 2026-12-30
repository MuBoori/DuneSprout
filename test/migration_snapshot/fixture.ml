open Framework_db
open Framework_migrate
module M = Migration
module S = Snapshot
module R = Migrator
let db = function Ok v -> v | Error e -> failwith (Error.message e)
let migrated = function Ok v -> v | Error e -> failwith (R.message e)

let table = Query.table "long_baseline"
let work = Query.table "historical_scratch"
let key = Query.column table "key" Sql_type.int64
let create = Schema.create_table table [Schema.key_column (Query.Key.unique key)]
let seed n = Schema.seed_int64_row table [key,n]
let version n = Printf.sprintf "%014d" n
let first ?(value=7L) ?(down=Some [Schema.drop_table table]) () =
  M.create ~version:(version 1) ~name:"baseline" ~up:[create;seed value] ~down
let historical = List.init 128 (fun i ->
  let add = Schema.create_table work [Schema.id "id"] and drop = Schema.drop_table work in
  let up, down = if i mod 2 = 0 then add, drop else drop, add in
  M.create ~version:(version (i + 2)) ~name:"historical_scratch" ~up:[up] ~down:(Some [down]))
let entries = first () :: historical
let pins = List.map (fun m -> M.version m,M.checksum m) entries
let baseline = M.manifest entries
let snapshot ?(actions=[create;seed 7L]) () = S.create ~name:"long_v1" ~prefix:pins ~actions
let suffix =
  let col = Query.column table "value" (Sql_type.option Sql_type.int64) in
  M.create ~version:(version 130) ~name:"optional_value"
    ~up:[Schema.add_column table (Schema.column "value" (Sql_type.option Sql_type.int64))]
    ~down:(Some [Schema.drop_column col])
let full = M.manifest (entries @ [suffix])

let checks () =
  let invalid f = match f () with exception Invalid_argument _ -> () | _ -> failwith "unchecked snapshot" in
  let make prefix actions = S.create ~name:"test" ~prefix ~actions in
  invalid (fun () -> make [] [create]);
  invalid (fun () -> make pins []);
  invalid (fun () -> make (List.rev pins) [create]);
  invalid (fun () -> make [(version 1,"wrong")] [create]);
  let pin = List.hd pins in
  let named name = S.create ~name ~prefix:[pin] ~actions:[create] in
  let alpha = named "alpha" and beta = named "beta" in
  let catalog = S.catalog [beta;alpha] in
  assert (List.map S.name (S.registered catalog) = ["alpha";"beta"]);
  assert (Option.map S.checksum (S.find catalog ~name:"beta") = Some (S.checksum beta));
  assert (Option.is_none (S.find catalog ~name:"missing"));
  invalid (fun () -> S.catalog [alpha;alpha]);
  invalid (fun () -> S.catalog (List.init 65 (fun i -> named ("snapshot_" ^ string_of_int i))));
  invalid (fun () -> make [pin;pin] [create]);
  invalid (fun () -> make pins (List.init 1025 (fun _ -> create)));
  assert (S.matches (snapshot ()) full);
  assert (not (S.matches (snapshot ()) (M.manifest [first ()])));
  assert (S.checksum (snapshot ()) <> S.checksum (snapshot ~actions:[create] ()))

let () = Eio_main.run @@ fun env ->
  checks ();
  let stdenv = (env :> Caqti_eio.stdenv) in
  let config = db (Postgres.Config.local_migration ~uri:(Sys.getenv "FRAMEWORK_MIGRATION_DATABASE_URL") ()) in
  let apply manifest plan = R.bootstrap ~stdenv config manifest plan in
  let reject manifest = match apply manifest (snapshot ()) with
    | Error R.Snapshot_mismatch -> () | _ -> failwith "historical drift accepted" in
  match Sys.argv.(1) with
  | "replay" -> ignore (migrated (R.up ~stdenv config baseline))
  | "bootstrap" -> migrated (apply full (snapshot ()))
  | "suffix" -> ignore (migrated (R.up ~stdenv config full))
  | "rollback-suffix" -> ignore (migrated (R.rollback ~steps:1 ~stdenv config full))
  | "drift-up" -> reject (M.manifest (first ~value:99L () :: historical))
  | "drift-down" -> reject (M.manifest (first ~down:None () :: historical))
  | "failure" ->
      (match apply baseline (snapshot ~actions:[create;seed 7L;seed 7L] ()) with
       | Error (R.Database _) -> () | _ -> failwith "expected seed conflict")
  | "demo-replay" ->
      let six = List.take 6 (M.entries Demo_data.App_migrations.manifest) in
      ignore (migrated (R.up ~stdenv config (M.manifest six)))
  | _ -> invalid_arg "unknown fixture operation"
