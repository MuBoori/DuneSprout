open Framework_db
let migration = Framework_migrate.Migration.create ~version:"20261204035959"
  ~name:"add_recipient_session_lock" ~down:None
  ~up:[Schema.add_column (Query.table "fw_sessions")
    (Schema.column "recipient_lock" (Sql_type.option Sql_type.int64))]
