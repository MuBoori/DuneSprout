open Framework_db

let migration =
  let table = Query.table "fw_session_flash" in
  let session_id = Query.column table "session_id" Sql_type.int64 in
  let expires = Query.column table "expires_ms" Db_time.scalar in
  let sessions = Query.table "fw_sessions" in
  let parent = Query.Key.identity (Query.column sessions "id" Sql_type.int64) in
  let module FK = Schema.Foreign_key in
  let reference = FK.required ~name:"fw_session_flash_session_fk" session_id ~parent in
  let reference = FK.with_actions ~on_delete:FK.Cascade ~on_update:FK.Restrict reference in
  Framework_migrate.Migration.create ~version:"20261205030000" ~name:"create_session_flash"
    ~up:[Schema.create_table table [
      Schema.key_column (Query.Key.unique session_id);
      Schema.time_column expires;
      Schema.column "notice" Sql_type.int64];
      Schema.Check.add (Schema.Check.make ~name:"fw_session_flash_notice_check"
        (Schema.Check.value (Query.column table "notice" Sql_type.int64) Schema.Check.Eq 1L));
      FK.add reference]
    ~down:(Some [Schema.drop_table table])
