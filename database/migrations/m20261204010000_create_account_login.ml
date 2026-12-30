(* Immutable v1 account-login schema and policy seeds. *)
open Framework_db
module Q = Query
module S = Schema

let accounts = Q.table "fw_accounts"
let sessions = Q.table "fw_sessions"
let session_gate = Q.table "fw_session_gate"
let form_gate = Q.table "fw_form_gate"
let login_gate = Q.table "fw_login_gate"
let form_buckets = Q.table "fw_form_buckets"
let login_buckets = Q.table "fw_login_buckets"

let number = Sql_type.int64
let text max_bytes = Sql_type.text ~max_bytes ()
let int_column name = S.column name number
let number_at table name = Q.column table name number
let time_at table name = Q.column table name Db_time.scalar
let account_id = Q.Key.identity (number_at accounts "id")

let create_accounts = S.create_table accounts [
  S.key_column account_id;
  S.column ~unique:true "email_key" (text 192);
  S.column "verifier" (text 128);
  S.column "active" Sql_type.bool;
  int_column "generation";
  int_column "credential_revision";
  int_column "lock_slot";
]

let create_sessions = S.create_table sessions [
  S.key_column (Q.Key.identity (number_at sessions "id"));
  S.column ~unique:true "session_digest" (text 43);
  S.column "csrf_digest" (text 43);
  S.optional_reference (Q.column sessions "account_id" (Sql_type.option number)) ~parent:account_id;
  int_column "generation";
  int_column "revision";
  S.time_column (time_at sessions "opened_ms");
  S.time_column (time_at sessions "observed_ms");
  S.time_column (time_at sessions "idle_end_ms");
  S.time_column (time_at sessions "absolute_end_ms");
]

let create_session_gate = S.create_table session_gate [
  S.key_column (Q.Key.unique (number_at session_gate "gate_key"));
  int_column "version";
  int_column "capacity";
  int_column "physical";
  S.time_column ~initial:`Epoch (time_at session_gate "floor_ms");
]

let create_quota_gate table = S.create_table table [
  S.key_column (Q.Key.unique (number_at table "id"));
  int_column "generation";
  int_column "physical";
  int_column "capacity";
  int_column "width_ms";
  int_column "global_limit";
  int_column "peer_limit";
  int_column "identifier_limit";
  S.time_column ~initial:`Epoch (time_at table "floor_ms");
]

let create_buckets table = S.create_table table [
  S.column ~unique:true "key" (text 256);
  int_column "attempts";
  S.time_column (time_at table "expires");
]

let seed_quota table ~global ~peer ~identifier =
  let col = number_at table in
  S.seed_int64_row table [
    col "id", 1L; col "generation", 1L; col "physical", 0L; col "capacity", 256L;
    col "width_ms", 60000L; col "global_limit", global; col "peer_limit", peer;
    col "identifier_limit", identifier;
  ]

let seed_session = S.seed_int64_row session_gate [
  number_at session_gate "gate_key", 1L;
  number_at session_gate "version", 1L;
  number_at session_gate "capacity", 256L;
  number_at session_gate "physical", 0L;
]

let migration = Framework_migrate.Migration.create
  ~version:"20261204010000" ~name:"create_account_login"
  ~up:[
    create_accounts; create_sessions; create_session_gate;
    create_quota_gate form_gate; create_quota_gate login_gate;
    create_buckets form_buckets; create_buckets login_buckets;
    S.create_index ~name:"fw_sessions_idle_end_ms_id_idx" sessions ["idle_end_ms"; "id"];
    S.create_index ~name:"fw_form_buckets_expires_key_idx" form_buckets ["expires"; "key"];
    S.create_index ~name:"fw_login_buckets_expires_key_idx" login_buckets ["expires"; "key"];
    seed_session;
    seed_quota form_gate ~global:120L ~peer:20L ~identifier:1L;
    seed_quota login_gate ~global:60L ~peer:12L ~identifier:5L;
  ]
  ~down:(Some (List.map S.drop_table [
    login_buckets; form_buckets; login_gate; form_gate; session_gate; sessions; accounts;
  ]))
