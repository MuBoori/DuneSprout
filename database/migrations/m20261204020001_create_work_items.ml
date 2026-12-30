(* The original job identifier survives pruning. Receipts stay tied to the work item. *)
open Framework_db
module Q = Query
module S = Schema
let items = Q.table "demo_work_items"
let receipts = Q.table "demo_work_receipts"
let item_id = Q.Key.identity (Q.column items "id" Sql_type.int64)
let migration = Framework_migrate.Migration.create
  ~version:"20261204020001" ~name:"create_work_items" ~down:None
  ~up:[
    S.create_table items [
      S.key_column item_id; S.column ~unique:true "op_key" (Sql_type.text ~max_bytes:32 ());
      S.column "original_job_id" Sql_type.int64; S.column "mode" (Sql_type.text ~max_bytes:32 ());
      S.column "requested_delay_ms" Sql_type.int64;
      S.column "pruned_job_id" (Sql_type.option Sql_type.int64)];
    S.create_table receipts [
      S.id "id"; S.reference (Q.column receipts "work_item_id" Sql_type.int64) ~parent:item_id];
    S.create_index ~unique:true ~name:"demo_work_receipt_item_idx" receipts ["work_item_id"];
  ]
