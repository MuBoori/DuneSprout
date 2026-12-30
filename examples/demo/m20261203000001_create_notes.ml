open Framework_db
let table = Query.table "notes"
let migration = Framework_migrate.Migration.create ~version:"20261203000001" ~name:"create_notes"
  ~up:[Schema.create_table table [Schema.id "id"; Schema.column "body" (Sql_type.text ~max_bytes:4096 ())]]
  ~down:(Some [Schema.drop_table table])
