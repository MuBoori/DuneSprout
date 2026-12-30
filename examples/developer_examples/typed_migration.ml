open Framework_db
module Migration = Framework_migrate.Migration

let check () =
  let table = Query.table "example_entries" in
  let label = Query.column table "label" (Sql_type.text ~max_bytes:120 ()) in
  let version = "20990101000001" and name = "example_entries" in
  let entry = Migration.create ~version ~name
    ~up:[Schema.create_table table [Schema.id "id";Schema.Default.column label "draft"]]
    ~down:(Some [Schema.drop_table table]) in
  match Migration.entries (Migration.manifest [entry]) with
  | [migration] when Migration.version migration = version && Migration.name migration = name &&
      String.length (Migration.checksum migration) = 64 && Option.is_some (Migration.down migration) -> Ok ()
  | _ -> Error ()
