open Framework_db
module Q = Query
module S = Schema
let inbox = Q.table "fw_notice_inbox"
let number table name = Q.column table name Sql_type.int64
let identity table = Q.Key.identity (number table "id")
let reference column parent =
  S.reference (number inbox column) ~parent:(identity (Q.table parent))

let migration = Framework_migrate.Migration.create
  ~version:"20261204040000" ~name:"create_notification_inbox" ~down:None
  ~up:[
    S.create_table inbox [
      S.key_column (identity inbox);
      reference "recipient_id" "fw_accounts"; reference "occurrence_id" "fw_event_occurrences";
      reference "delivery_id" "fw_event_deliveries";
      S.column "request_id" (Sql_type.text ~max_bytes:32 ());
      S.column ~unique:true "public_id" (Sql_type.text ~max_bytes:43 ());
      S.column "content" (Sql_type.text ~max_bytes:32 ());
      S.optional_time_column (Q.column inbox "delivered_ms" (Sql_type.option Db_time.scalar));
      S.optional_time_column (Q.column inbox "read_ms" (Sql_type.option Db_time.scalar))];
    S.create_index ~unique:true ~name:"fw_notice_owner_request_idx" inbox ["recipient_id";"request_id"];
    S.create_index ~unique:true ~name:"fw_notice_occurrence_idx" inbox ["occurrence_id"];
    S.create_index ~unique:true ~name:"fw_notice_delivery_idx" inbox ["delivery_id"];
    S.create_index ~name:"fw_notice_owner_order_idx" inbox ["recipient_id";"id"]]
