(* Immutable v1 storage. Future schema changes require new migrations. *)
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

let queue = [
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

(* The original job identifier survives pruning. Receipts stay tied to the work item. *)
let items = Q.table "fw_native_items"
let receipts = Q.table "fw_native_receipts"
let item_id = Q.Key.identity (Q.column items "id" Sql_type.int64)
let intent = [
    S.create_table items [
      S.key_column item_id; S.column ~unique:true "op_key" (Sql_type.text ~max_bytes:32 ());
      S.column "original_job_id" Sql_type.int64; S.column "mode" (Sql_type.text ~max_bytes:32 ());
      S.column "requested_delay_ms" Sql_type.int64;
      S.column "pruned_job_id" (Sql_type.option Sql_type.int64)];
    S.create_table receipts [
      S.id "id"; S.reference (Q.column receipts "work_item_id" Sql_type.int64) ~parent:item_id];
    S.create_index ~unique:true ~name:"fw_native_receipt_item_idx" receipts ["work_item_id"];
  ]

let actions = queue @ intent
