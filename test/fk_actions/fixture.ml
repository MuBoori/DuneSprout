open Framework_db
open Framework_migrate

module F = Schema.Foreign_key
let parents = Query.table "action_parents"
let cascades = Query.table "action_cascades"
let clears = Query.table "action_clears"
let defaults = Query.table "action_defaults"
let guards = Query.table "action_guards"
let key t = Query.column t "k" Sql_type.int64
let part t = Query.column t "part" Sql_type.int64
let optional t name = Query.column t name (Sql_type.option Sql_type.int64)
let parent = Query.Key.unique (key parents)
let parent_pair = Schema.Unique.make ~name:"action_parent_pair" (key parents) [Field (part parents)]
let cascade = F.composite ~name:"cascade_fk" ~parent:parent_pair
    (F.pair (key cascades) ~parent:(key parents)) [F.optional_child (optional cascades "part") ~parent:(part parents)]
let clear = F.composite ~name:"clear_fk" ~parent:parent_pair
    (F.optional_child (optional clears "k") ~parent:(key parents))
    [F.optional_child (optional clears "part") ~parent:(part parents)]
let default = F.required ~name:"default_fk" (key defaults) ~parent
let guard = F.required ~name:"guard_fk" (key guards) ~parent
let legacy = [cascade; clear; default; guard]
let settings = [
  F.with_actions ~on_delete:Cascade ~on_update:Cascade cascade;
  F.with_actions ~on_delete:Set_null ~on_update:Set_null clear;
  F.with_actions ~on_delete:Set_default ~on_update:Set_default default;
  F.with_actions ~on_delete:No_action ~on_update:Restrict guard]
let staged fk = F.add ~validation:`After_backfill fk
let install fk = F.add_with_timing ~validation:`After_backfill ~timing:Initially_deferred fk
let migrate n name up down = Migration.create ~version:(Printf.sprintf "%014d" n) ~name ~up ~down:(Some down)
let base = migrate 1 "action_tables"
    [Schema.create_table parents [Schema.key_column parent; Schema.column "part" Sql_type.int64];
     Schema.Unique.add parent_pair;
     Schema.create_table cascades [Schema.column "k" Sql_type.int64; Schema.Default.column (optional cascades "part") None];
     Schema.create_table clears [Schema.Default.column (optional clears "k") None; Schema.Default.column (optional clears "part") None];
     Schema.create_table defaults [Schema.Default.column (key defaults) 1L];
     Schema.create_table guards [Schema.column "k" Sql_type.int64]]
    (List.map Schema.drop_table [guards;defaults;clears;cascades;parents])
let restrictions = migrate 2 "restrict_actions" (List.map staged legacy) (List.map F.drop legacy)
let policy fks = migrate 3 "change_actions" (List.map F.drop legacy @ List.map install fks)
    (List.map F.drop fks @ List.map staged legacy)
let validate = migrate 4 "validate_actions" (List.map F.validate settings)
    (List.map F.drop settings @ List.map install settings)
let configured = [base;restrictions;policy settings]
let full = Migration.manifest (configured @ [validate])
let db = function Ok x -> x | Error e -> failwith (Error.message e)
let migrated = function Ok x -> x | Error e -> failwith (Migrator.message e)

let definitions () =
  let refuse f = match f () with exception Invalid_argument _ -> () | _ -> failwith "expected nullable child rejection" in
  refuse (fun () -> F.with_actions ~on_delete:Set_null ~on_update:Cascade cascade);
  refuse (fun () -> F.with_actions ~on_delete:Restrict ~on_update:Set_null default);
  assert (Schema.sql (F.add cascade) = Schema.sql (F.add (F.with_actions ~on_delete:Restrict ~on_update:Restrict cascade)))

let parent_write stdenv mode =
  let number = Sql_type.scalar Sql_type.int64 in
  let parameter = Query.param Sql_type.int64 in
  let delete = Query.delete parents ~params:number ~where:(Query.equal (key parents) parameter) in
  let update = Query.update parents ~params:(Sql_type.pair number (Sql_type.pair number number))
      [Query.set (key parents) (Query.left parameter);
       Query.set (part parents) (Query.right number (Query.left parameter))]
      ~where:(Query.equal (key parents) (Query.right number (Query.right number parameter))) in
  let value = Int64.of_string Sys.argv.(2) in
  let config = db (Postgres.Config.local_runtime ~user:"framework_app" ~uri:(Sys.getenv "FRAMEWORK_TEST_APP_URI") ()) in
  let result = Postgres.with_connection ~stdenv config (fun s -> Postgres.transaction s (fun () ->
    let changed = if mode = "update" then Postgres.exec s update (Int64.succ value, (Int64.add value 2L,value))
                  else Postgres.exec s delete value in
    match changed with
    | Ok 1 when mode = "undo-delete" -> Error Error.Invalid_data
    | Ok 1 -> Ok ()
    | Ok _ -> failwith "unexpected parent count" | Error _ as e -> e)) in
  match mode, result with
  | ("delete" | "update"), Ok () | "deny", Error Error.Database | "restricted", Error Error.Conflict
  | "undo-delete", Error Error.Invalid_data -> ()
  | _ -> failwith "unexpected parent write result"

let () = Eio_main.run @@ fun env ->
  definitions ();
  let stdenv = (env :> Caqti_eio.stdenv) in
  let config = db (Postgres.Config.local_migration ~uri:(Sys.getenv "FRAMEWORK_TEST_MIGRATION_URI") ()) in
  let up steps = Migrator.up ~stdenv config (Migration.manifest steps) in
  match Sys.argv.(1) with
  | ("delete" | "update" | "undo-delete" | "restricted" | "deny") as mode -> parent_write stdenv mode
  | "base" -> ignore (migrated (up [base]))
  | "restrictions" -> ignore (migrated (up [base;restrictions]))
  | "configure" -> ignore (migrated (up configured))
  | "blocked-validation" -> (match Migrator.up ~stdenv config full with Error (Migrator.Database _) -> () | _ -> failwith "expected historical orphan")
  | "validate" -> ignore (migrated (Migrator.up ~stdenv config full))
  | "drift" -> (match up [base;restrictions;policy legacy] with Error (Migrator.Drift _) -> () | _ -> failwith "expected action drift")
  | "rollback" -> ignore (migrated (Migrator.rollback ~stdenv config ~steps:1 full))
  | _ -> invalid_arg "unknown operation"
