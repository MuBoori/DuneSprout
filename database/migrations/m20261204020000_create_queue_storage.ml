(* Versioned queue storage. Cross-column lifecycle checks belong to the repository. *)
open Framework_db
module Q = Query
module S = Schema
let gate = Q.table "fw_job_gate"
let jobs = Q.table "fw_jobs"
let integer name = S.column name Sql_type.int64
let time table name = Q.column table name Db_time.scalar
let gate_key = Q.column gate "gate_key" Sql_type.int64
let physical = Q.column gate "physical" Sql_type.int64

let migration = Framework_migrate.Migration.create
  ~version:"20261204020000" ~name:"create_queue_storage" ~down:None
  ~up:[
    S.create_table gate [
      S.key_column (Q.Key.unique gate_key); integer "physical";
      S.time_column ~initial:`Epoch (time gate "floor_ms")];
    S.seed_int64_row gate [gate_key, 1L; physical, 0L];
    S.create_table jobs [
      S.id "id"; S.column ~unique:true "op_key" (Sql_type.text ~max_bytes:32 ());
      S.column "job_name" (Sql_type.text ~max_bytes:64 ()); integer "version";
      S.column "payload" (Sql_type.text ~max_bytes:4096 ()); S.column "active" Sql_type.bool;
      integer "state"; integer "attempt"; S.time_column (time jobs "next_ms");
      S.time_column (time jobs "floor_ms"); integer "reason"; integer "lock_slot"];
    S.create_index ~name:"fw_jobs_claim_idx" jobs ["job_name"; "version"; "active"; "next_ms"; "id"];
    S.create_index ~name:"fw_jobs_retention_idx" jobs ["active"; "next_ms"; "id"];
  ]
