open Framework_db
module Q = Query
module S = Schema

let table = Q.table "fw_recovery_tokens"
let ciphertext = Q.column table "mail_ciphertext" (Sql_type.option (Sql_type.text ~max_bytes:512 ()))
let attempts = Q.column table "mail_attempts" Sql_type.int64

let migration = Framework_migrate.Migration.create
  ~version:"20261204100001" ~name:"add_recovery_mail_outbox"
  ~up:[
    S.add_column table (S.column "mail_ciphertext" (Sql_type.option (Sql_type.text ~max_bytes:512 ())));
    S.add_column table (S.Default.column attempts 0L);
    S.Check.(add (make ~name:"fw_recovery_mail_attempt_budget"
      (and_ (value attempts Ge 0L) (value attempts Le 2L))));
  ]
  ~down:(Some [S.Check.drop S.Check.(make ~name:"fw_recovery_mail_attempt_budget" (value attempts Ge 0L));
               S.drop_column attempts; S.drop_column ciphertext])
