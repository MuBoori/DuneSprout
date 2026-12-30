(* Optional reset token schema. The test manifest exercises this migration
   independently before the local recovery endpoints are enabled. *)
open Framework_db
module Q = Query
module S = Schema

let accounts = Q.table "fw_accounts"
let gate = Q.table "fw_recovery_gate"
let tokens = Q.table "fw_recovery_tokens"
let number table name = Q.column table name Sql_type.int64
let timestamp table name = Q.column table name Db_time.scalar
let owner = number tokens "account_id"
let gate_id = number gate "id"
let issued = timestamp tokens "issued_ms"
let expiry = timestamp tokens "expires_ms"

let migration = Framework_migrate.Migration.create
  ~version:"20261204100000" ~name:"create_account_recovery"
  ~up:[
    S.create_table gate [
      S.key_column (Q.Key.unique gate_id);
      S.time_column ~initial:`Epoch (timestamp gate "floor_ms");
    ];
    S.seed_int64_row gate [gate_id, 1L];
    S.create_table tokens [
      S.key_column (Q.Key.unique owner);
      S.column ~unique:true "reset_digest" (Sql_type.text ~max_bytes:43 ());
      S.column "generation" Sql_type.int64;
      S.column "credential_revision" Sql_type.int64;
      S.time_column issued;
      S.time_column expiry;
    ];
    S.Foreign_key.(add (required ~name:"fw_recovery_tokens_owner_fk" owner
      ~parent:(Q.Key.identity (number accounts "id"))));
    S.Check.(add (make ~name:"fw_recovery_tokens_expiry_after_issue" (columns issued Lt expiry)));
  ]
  ~down:(Some [S.drop_table tokens; S.drop_table gate])
