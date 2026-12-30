open Framework_db
module Q = Query
module S = Schema

let gate = Q.table "fw_event_gate"
let occurrences = Q.table "fw_event_occurrences"
let deliveries = Q.table "fw_event_deliveries"
let receipts = Q.table "fw_event_receipts"
let requests = Q.table "demo_report_requests"
let index = Q.table "demo_report_index"
let audit = Q.table "demo_report_audit"

let integer name = S.column name Sql_type.int64
let text ?unique name max_bytes = S.column ?unique name (Sql_type.text ~max_bytes ())
let int_field table name = Q.column table name Sql_type.int64
let identity table = Q.Key.identity (int_field table "id")
let reference table name parent = S.reference (int_field table name) ~parent:(identity parent)
let gate_key = int_field gate "gate_key"
let retained = int_field gate "retained"
let projection table =
  S.create_table table [S.id "id"; reference table "delivery_id" deliveries;
                        reference table "report_id" requests]

let migration = Framework_migrate.Migration.create
  ~version:"20261204030000" ~name:"create_event_delivery" ~down:None
  ~up:[
    S.create_table gate [S.key_column (Q.Key.unique gate_key); integer "retained"];
    S.seed_int64_row gate [gate_key, 1L; retained, 0L];
    S.create_table occurrences [
      S.id "id"; text ~unique:true "event_key" 24; text "event_name" 64;
      integer "event_version"; text "payload" 32; integer "plan_version"; integer "plan_count"];
    S.create_table requests [S.id "id"; reference requests "occurrence_id" occurrences];
    S.create_index ~unique:true ~name:"demo_report_request_event_idx" requests ["occurrence_id"];
    S.create_table deliveries [
      S.id "id"; reference deliveries "occurrence_id" occurrences; integer "slot"; integer "ordinal";
      text "listener_name" 64; integer "listener_version"; text "job_name" 64; integer "job_version";
      text ~unique:true "op_key" 32; S.column ~unique:true "original_job_id" Sql_type.int64;
      S.column "pruned_job_id" (Sql_type.option Sql_type.int64)];
    S.create_index ~unique:true ~name:"fw_event_delivery_slot_idx" deliveries ["occurrence_id"; "slot"];
    S.create_index ~unique:true ~name:"fw_event_delivery_order_idx" deliveries ["occurrence_id"; "ordinal"];
    projection index;
    S.create_index ~unique:true ~name:"demo_report_index_delivery_idx" index ["delivery_id"];
    projection audit;
    S.create_index ~unique:true ~name:"demo_report_audit_delivery_idx" audit ["delivery_id"];
    S.create_table receipts [S.id "id"; reference receipts "delivery_id" deliveries];
    S.create_index ~unique:true ~name:"fw_event_receipt_delivery_idx" receipts ["delivery_id"];
  ]
