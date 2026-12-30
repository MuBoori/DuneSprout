open Framework_db
module Q = Query
module S = Sql_type

let event_key = S.text ~max_bytes:24 ()
let name = S.text ~max_bytes:64 ()
let short_text = S.text ~max_bytes:32 ()
let number table column = Q.column table column S.int64

module Gate = struct
  let table = Q.table "fw_event_gate"
  let gate_key = number table "gate_key"
  let retained = number table "retained"
end

module Occurrence = struct
  let table = Q.table "fw_event_occurrences"
  let id = number table "id"
  let event_key = Q.column table "event_key" event_key
  let event_name = Q.column table "event_name" name
  let event_version = number table "event_version"
  let payload = Q.column table "payload" short_text
  let plan_version = number table "plan_version"
  let plan_count = number table "plan_count"
end

module Delivery = struct
  let table = Q.table "fw_event_deliveries"
  let id = number table "id"
  let occurrence_id = number table "occurrence_id"
  let slot = number table "slot"
  let ordinal = number table "ordinal"
  let listener_name = Q.column table "listener_name" name
  let listener_version = number table "listener_version"
  let job_name = Q.column table "job_name" name
  let job_version = number table "job_version"
  let op_key = Q.column table "op_key" short_text
  let original_job_id = number table "original_job_id"
  let pruned_job_id = Q.column table "pruned_job_id" (S.option S.int64)
end

module Request = struct
  let table = Q.table "demo_report_requests"
  let id = number table "id"
  let occurrence_id = number table "occurrence_id"
end

module type Projection = sig
  val table : Q.table
  val id : int64 Q.column
  val delivery_id : int64 Q.column
  val report_id : int64 Q.column
end

module Projection(T:sig val table : Q.table end) = struct
  let table = T.table
  let id = number table "id"
  let delivery_id = number table "delivery_id"
  let report_id = number table "report_id"
end
module Index = Projection(struct let table = Q.table "demo_report_index" end)
module Audit = Projection(struct let table = Q.table "demo_report_audit" end)

module Receipt = struct
  let table = Q.table "fw_event_receipts"
  let id = number table "id"
  let delivery_id = number table "delivery_id"
end
