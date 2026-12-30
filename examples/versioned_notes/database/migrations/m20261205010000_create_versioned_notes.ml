open Framework_db
open Note_layout
let migration = Framework_migrate.Migration.create ~version:"20261205010000" ~name:"create_versioned_notes"
  ~up:(Schema.Model_v1.authority @ [
    Schema.create_table folders [Schema.key_column (identity folders);Schema.Row_lock.column folder_lock];
    Schema.create_table notes ([Schema.key_column (identity notes);Schema.column "body" body_type;
      Schema.column "folder_id" (Sql_type.option Sql_type.int64)] @ Schema.Model_v1.columns history);
    Schema.Foreign_key.add (Relation.foreign_key parent);Schema.Model_v1.track history])
  ~down:None
