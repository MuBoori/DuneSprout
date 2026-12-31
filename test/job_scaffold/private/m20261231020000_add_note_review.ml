open Framework_db
let table = Query.table "fw_owner_notes"
let job_id = Query.column table "review_job_id" (Sql_type.option Sql_type.int64)
let migration = Framework_migrate.Migration.create ~version:"20261231020000" ~name:"add_note_review"
  ~up:[Schema.add_column table (Schema.column ~unique:true "review_job_id" (Sql_type.option Sql_type.int64))]
  ~down:(Some [Schema.drop_column job_id])
