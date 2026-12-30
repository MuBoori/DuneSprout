open Framework_db
module Q = Query
module S = Schema

let gate_request = Q.table "fw_registration_request_gate"
let gate_redeem = Q.table "fw_registration_verify_gate"
let bucket_request = Q.table "fw_registration_request_buckets"
let bucket_redeem = Q.table "fw_registration_verify_buckets"
let number table name = Q.column table name Sql_type.int64
let create_gate table =
  let col = number table in
  S.create_table table [
    S.key_column (Q.Key.unique (col "id"));
    S.column "generation" Sql_type.int64;
    S.column "physical" Sql_type.int64;
    S.column "capacity" Sql_type.int64;
    S.column "width_ms" Sql_type.int64;
    S.column "global_limit" Sql_type.int64;
    S.column "peer_limit" Sql_type.int64;
    S.column "identifier_limit" Sql_type.int64;
    S.time_column ~initial:`Epoch (Q.column table "floor_ms" Db_time.scalar);
  ]
let create_buckets table =
  S.create_table table [
    S.column ~unique:true "key" (Sql_type.text ~max_bytes:256 ());
    S.column "attempts" Sql_type.int64;
    S.time_column (Q.column table "expires" Db_time.scalar);
  ]
let seed table global peer identifier =
  let col = number table in
  S.seed_int64_row table [col "id",1L; col "generation",1L; col "physical",0L;
    col "capacity",256L; col "width_ms",60000L; col "global_limit",global;
    col "peer_limit",peer; col "identifier_limit",identifier]
let migration = Framework_migrate.Migration.create
  ~version:"20261204100004" ~name:"add_registration_admission"
  ~up:[create_gate gate_request; create_gate gate_redeem;
       create_buckets bucket_request; create_buckets bucket_redeem;
       S.create_index ~name:"fw_registration_request_buckets_expiry_idx" bucket_request ["expires";"key"];
       S.create_index ~name:"fw_registration_verify_buckets_expiry_idx" bucket_redeem ["expires";"key"];
       seed gate_request 30L 8L 3L; seed gate_redeem 24L 8L 1L]
  ~down:(Some (List.map S.drop_table [bucket_request;bucket_redeem;gate_request;gate_redeem]))
