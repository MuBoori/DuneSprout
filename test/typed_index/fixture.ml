open Framework_db
open Framework_migrate

module I = Schema.Index
let table = Query.table "entries"
let field name scalar = Query.column table name scalar
let id = field "id" Sql_type.int64
let group = field "group_id" Sql_type.int
let rank = field "rank" (Sql_type.option Sql_type.int64)
let label = field "label" (Sql_type.text ~max_bytes:64 ())
let first = Query.asc group
let rest = [Query.desc rank; Query.asc id]
let ordered name = I.make ~name first rest
let order = ordered "entries_order"
let next_order = ordered "entries_by_rank"
let read terms = Query.select table ~params:Sql_type.unit (Query.field id) ~where:Query.all ~order_by:terms ~limit:11
let forward = read (first :: rest)
let backward = read [Query.desc group; Query.asc rank; Query.desc id]
let identity name = I.make ~unique:true ~name (Query.desc group) [Query.asc label]
let unique = identity "entries_identity"
let next_unique = identity "entries_by_label"
let migration n name up down = Migration.create ~version:(Printf.sprintf "%014d" n) ~name ~up ~down:(Some down)
let base = migration 1 "entries" [Schema.create_table table [Schema.key_column (Query.Key.identity id);
    Schema.Default.column group 1; Schema.Default.column rank None; Schema.Default.column label "sample"]]
    [Schema.drop_table table]
let indexes = migration 2 "entry_indexes" [I.add order; I.add unique] [I.drop order; I.drop unique]
let history = Migration.manifest [base;indexes]
let renames = migration 3 "rename_entry_indexes"
    [I.rename order ~to_:next_order; I.rename unique ~to_:next_unique]
    [I.rename next_unique ~to_:unique; I.rename next_order ~to_:order]
let renamed = Migration.manifest [base;indexes;renames]
let definitions () =
  let invalid f = match f () with exception Invalid_argument _ -> () | _ -> failwith "expected invalid index" in
  invalid (fun () -> I.make ~name:"entries_order" (Query.asc id) [Query.desc id]);
  invalid (fun () -> I.make ~name:"entries_order" (Query.asc id)
    [Query.desc (Query.column (Query.table "other") "field" Sql_type.int64)]);
  invalid (fun () -> I.make ~name:"bad.name" (Query.asc id) []);
  invalid (fun () -> I.rename order ~to_:order);
  invalid (fun () -> I.rename order ~to_:(I.make ~name:"new_order" (Query.desc group) rest));
  invalid (fun () -> I.rename order ~to_:(I.make ~unique:true ~name:"new_order" first rest));
  invalid (fun () -> I.rename order ~to_:(I.make ~name:"new_order" (Query.asc (Query.column (Query.table "other") "group_id" Sql_type.int)) []));
  let key i = Query.asc (field ("c" ^ string_of_int i) Sql_type.int64) in
  ignore (I.make ~name:"at_limit" (Query.asc id) (List.init 31 key));
  invalid (fun () -> I.make ~name:"too_wide" (Query.asc id) (List.init 32 key));
  let rec endless = Query.asc id :: endless in
  invalid (fun () -> I.make ~name:"unbounded" (Query.asc id) endless)

let () = Eio_main.run @@ fun env ->
  definitions ();
  let get = function Ok x -> x | Error e -> failwith (Migrator.message e) in
  let config = match Postgres.Config.local_migration ~uri:(Sys.getenv "FRAMEWORK_TEST_MIGRATION_URI") () with
    | Ok c -> c | Error e -> failwith (Error.message e) in
  let stdenv = (env :> Caqti_eio.stdenv) in
  let read_rows query =
    let checked = function Ok x -> x | Error e -> failwith (Error.message e) in
    let runtime = checked (Postgres.Config.local_runtime ~user:"framework_app" ~uri:(Sys.getenv "FRAMEWORK_TEST_APP_URI") ()) in
    let rows = checked (Postgres.with_connection ~stdenv runtime (fun s -> Postgres.collect s query ())) in
    List.iter (Printf.printf "%Ld\n") rows in
  match Sys.argv.(1) with
  | "forward" -> read_rows forward
  | "backward" -> read_rows backward
  | "forward-sql" -> print_endline (Query.sql forward)
  | "backward-sql" -> print_endline (Query.sql backward)
  | "init" -> ignore (get (Migrator.up ~stdenv config (Migration.manifest [base])))
  | "rename" -> ignore (get (Migrator.up ~stdenv config renamed))
  | "undo-rename" -> ignore (get (Migrator.rollback ~stdenv config ~steps:1 renamed))
  | "rename-collision" -> (match Migrator.up ~stdenv config renamed with
      | Error (Migrator.Database _) -> () | _ -> failwith "expected rename collision")
  | "rename-guard" ->
      let owner = Query.table Sys.argv.(2) in
      let kind = Sys.argv.(3) and name = Sys.argv.(4) in
      let descriptor name = I.make ~unique:(kind = "unique") ~name (Query.asc (Query.column owner "id" Sql_type.int64)) [] in
      let source = descriptor name and target = descriptor "unexpected_rename" in
      let attempt = migration 3 "guard_index_owner"
          [I.rename source ~to_:target] [I.rename target ~to_:source] in
      (match Migrator.up ~stdenv config (Migration.manifest [base;indexes;attempt]) with
       | Error (Migrator.Database _) -> () | _ -> failwith "expected guarded index rename refusal")
  | "apply" -> ignore (get (Migrator.up ~stdenv config history))
  | "drift" ->
      let changed = I.make ~name:"entries_order" (Query.desc group) rest in
      let changed_indexes = migration 2 "entry_indexes" [I.add changed; I.add unique] [I.drop order; I.drop unique] in
      (match Migrator.up ~stdenv config (Migration.manifest [base;changed_indexes]) with
       | Error (Migrator.Drift _) -> () | _ -> failwith "expected index ordering drift")
  | "refuse" -> (match Migrator.up ~stdenv config history with
      | Error (Migrator.Database _) -> () | _ -> failwith "expected failed index build")
  | "blocked-rollback" -> (match Migrator.rollback ~stdenv config ~steps:1 history with
      | Error (Migrator.Database _) -> () | _ -> failwith "expected guarded index rollback refusal")
  | "rollback" -> ignore (get (Migrator.rollback ~stdenv config ~steps:1 history))
  | _ -> invalid_arg "unknown command"
