(* Optional pending registration and immutable verification evidence. *)
open Framework_db
module Q = Query
module S = Schema

let accounts = Q.table "fw_accounts"
let gate = Q.table "fw_registration_gate"
let pending = Q.table "fw_registration_pending"
let verified = Q.table "fw_verified_emails"
let number table name = Q.column table name Sql_type.int64
let timestamp table name = Q.column table name Db_time.scalar
let gate_id = number gate "id"
let key = Q.column pending "email_key" (Sql_type.text ~max_bytes:192 ())
let issued = timestamp pending "issued_ms"
let expires = timestamp pending "expires_ms"
let attempts = number pending "mail_attempts"
let owner = number verified "account_id"

let migration = Framework_migrate.Migration.create
  ~version:"20261204100003" ~name:"create_account_registration"
  ~up:[
    S.create_table gate [
      S.key_column (Q.Key.unique gate_id);
      S.column "physical" Sql_type.int64;
      S.time_column ~initial:`Epoch (timestamp gate "floor_ms");
    ];
    S.seed_int64_row gate [gate_id,1L;number gate "physical",0L];
    S.create_table pending [
      S.key_column (Q.Key.unique key);
      S.column ~unique:true "verification_digest" (Sql_type.text ~max_bytes:43 ());
      S.time_column issued;
      S.time_column expires;
      S.column "mail_ciphertext" (Sql_type.option (Sql_type.text ~max_bytes:512 ()));
      S.column "mail_attempts" Sql_type.int64;
    ];
    S.Check.(add (make ~name:"fw_registration_pending_expiry_after_issue" (columns issued Lt expires)));
    S.Check.(add (make ~name:"fw_registration_pending_attempt_budget"
      (and_ (value attempts Ge 0L) (value attempts Le 2L))));
    S.create_index ~name:"fw_registration_pending_expiry_idx" pending ["expires_ms";"email_key"];
    S.create_table verified [
      S.key_column (Q.Key.unique owner);
      S.column "email_key" (Sql_type.text ~max_bytes:192 ());
      S.time_column (timestamp verified "verified_ms");
    ];
    S.Foreign_key.(add (required ~name:"fw_verified_emails_owner_fk" owner
      ~parent:(Q.Key.identity (number accounts "id"))));
  ]
  ~down:(Some (List.map S.drop_table [verified;pending;gate]))
