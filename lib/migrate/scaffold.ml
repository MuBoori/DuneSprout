type t = { filename : string; version : string; source : string }

let plan ~name ~version =
  let valid_name = try ignore (Framework_db.Identifier.make name); true with Invalid_argument _ -> false in
  if not valid_name || not (Migration.valid_version version) then Error () else
  let filename = "m" ^ version ^ "_" ^ name ^ ".ml" in
  let source = Printf.sprintf {|(* Review the table and columns, then register this module in App_migrations. *)
open Framework_db
let table = Query.table %S
let migration = Framework_migrate.Migration.create ~version:%S ~name:%S
  ~up:[Schema.create_table table [Schema.id "id"]]
  ~down:(Some [Schema.drop_table table])
|} name version name in
  Ok { filename; version; source }

let version_at time =
  let tm = Unix.gmtime time in
  Printf.sprintf "%04d%02d%02d%02d%02d%02d" (tm.tm_year + 1900) (tm.tm_mon + 1)
    tm.tm_mday tm.tm_hour tm.tm_min tm.tm_sec

let version plan = plan.version
let path plan = "database/migrations/" ^ plan.filename
let source plan = plan.source
let next_actions = [
  "Review the generated schema";
  "Register the module in App_migrations.manifest and its Dune modules";
  "In the framework demo, record the reviewed source in config/trusted-modules.md. Add the source and destination to external_migrations in config/demo-boundary.json and update the examples/demo/dune digest there after review";
  "Build, run policy checks and real-database tests";
  "Check the reviewed version and checksum on the intended binary with verify --expect-migration-version VERSION --expect-checksum SHA256 --json";
  "With separate database authorization, preview the reviewed step using migrate --expect-version VERSION --expect-checksum SHA256 --pretend --json";
  "Apply the same pin only after reviewing the preview. Reconcile commit_unknown on a fresh connection before any further write";
]

let write ~cwd plan =
  Workspace_file.write ~cwd ~parent:"database" ~directory:"migrations" ~filename:plan.filename plan.source
