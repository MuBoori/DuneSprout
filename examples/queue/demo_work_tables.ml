open Framework_db
let mode = Sql_type.text ~max_bytes:32 ()
module Item = struct
  let table = Query.table "demo_work_items"
  let column name scalar = Query.column table name scalar
  let id = column "id" Sql_type.int64
  let op_key = column "op_key" Queue_storage.Columns.operation_key
  let original_job_id = column "original_job_id" Sql_type.int64
  let mode = column "mode" mode
  let requested_delay_ms = column "requested_delay_ms" Sql_type.int64
  let pruned_job_id = column "pruned_job_id" (Sql_type.option Sql_type.int64)
end
module Receipt = struct
  let table = Query.table "demo_work_receipts"
  let id = Query.column table "id" Sql_type.int64
  let work_item_id = Query.column table "work_item_id" Sql_type.int64
end
