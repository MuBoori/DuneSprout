open Framework_db
open Framework_migrate

module F = Schema.Foreign_key
let int = Sql_type.int64
let parents = Query.table "timing_parents"
let children = Query.table "timing_children"
let parts = Query.table "timing_parts"
let key table = Query.column table "k" int
let group table = Query.column table "group_id" int
let parent = Query.Key.unique (key parents)
let parent_pair = Schema.Unique.make ~name:"parent_pair" (key parents) [Field (group parents)]
let single = F.required ~name:"single_fk" (key children) ~parent
let pair = F.composite ~name:"pair_fk" ~parent:parent_pair
    (F.pair (key parts) ~parent:(key parents)) [F.pair (group parts) ~parent:(group parents)]
let migrate n name up down = Migration.create ~version:(Printf.sprintf "%014d" n) ~name ~up ~down:(Some down)
let base = migrate 1 "timing_tables"
    [Schema.create_table parents [Schema.key_column parent; Schema.Default.column (group parents) 1L];
     Schema.Unique.add parent_pair; Schema.create_table children [Schema.column "k" int];
     Schema.create_table parts [Schema.column "k" int; Schema.Default.column (group parts) 1L]]
    [Schema.drop_table parts;Schema.drop_table children;Schema.drop_table parents]
let add = migrate 2 "timing_keys" [F.add single; F.add_with_timing ~validation:`After_backfill ~timing:Initially_immediate pair]
    [F.drop pair; F.drop single]
let change target = migrate 3 "defer_keys"
    [F.set_timing single Initially_deferred; F.set_timing target Initially_deferred]
    [F.set_timing pair Initially_immediate; F.set_timing single Not_deferrable]
let full = Migration.manifest [base;add;change pair]
let checked = function Ok v -> v | Error e -> failwith (Error.message e)
let migrated = function Ok v -> v | Error e -> failwith (Migrator.message e)

let insert table =
  let k = key table in
  Query.insert table ~params:(Sql_type.scalar int) [Query.set k (Query.param int)] ~returning:(Query.field k)
let child = insert children
let compound = insert parts
let parent_row = insert parents
let transaction stdenv mode =
  let config = checked (Postgres.Config.local_runtime ~user:"framework_app" ~uri:(Sys.getenv "FRAMEWORK_TEST_APP_URI") ()) in
  let callback_completed = ref false in
  let value = match mode with "ordered" -> 11L | "unresolved" -> 12L | _ -> 13L in
  let ( let* ) = Result.bind in
  let result = Postgres.with_connection ~stdenv config (fun s -> Postgres.transaction s (fun () ->
    let* _ = Postgres.find s child value in
    let* _ = Postgres.find s compound value in
    let* () = if mode = "unresolved" then Ok () else Result.map ignore (Postgres.find s parent_row value) in
    callback_completed := true; Ok ())) in
  match mode, result, !callback_completed with
  | "immediate", Error Error.Conflict, false | "ordered", Ok (), true
  | "unresolved", Error Error.Commit_unknown, true -> ()
  | _ -> failwith "unexpected transaction outcome or check timing"

let () = Eio_main.run @@ fun env ->
  let stdenv = (env :> Caqti_eio.stdenv) in
  let config = checked (Postgres.Config.local_migration ~uri:(Sys.getenv "FRAMEWORK_TEST_MIGRATION_URI") ()) in
  let up manifest = Migrator.up ~stdenv config manifest in
  match Sys.argv.(1) with
  | "install" -> ignore (migrated (up (Migration.manifest [base;add])))
  | "change" -> ignore (migrated (up full))
  | "bad-change" ->
      let missing = F.required ~name:"missing_fk" (key children) ~parent in
      (match up (Migration.manifest [base;add;change missing]) with
       | Error (Migrator.Database _) -> () | _ -> failwith "expected atomic DDL failure")
  | "drift" ->
      let other = migrate 3 "defer_keys"
          [F.set_timing single Initially_immediate; F.set_timing pair Initially_deferred]
          [F.set_timing pair Initially_immediate; F.set_timing single Not_deferrable] in
      (match up (Migration.manifest [base;add;other]) with
       | Error (Migrator.Drift _) -> () | _ -> failwith "expected timing checksum drift")
  | "rollback" -> ignore (migrated (Migrator.rollback ~stdenv config ~steps:1 full))
  | ("immediate" | "ordered" | "unresolved") as mode -> transaction stdenv mode
  | _ -> invalid_arg "unknown operation"
