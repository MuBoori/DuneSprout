open Framework_db
module Q = Query
module S = Sql_type

let table = Q.table "fw_notice_inbox"
let public_text = S.text ~max_bytes:43 ()
let request_text = S.text ~max_bytes:32 ()
let content_text = S.text ~max_bytes:32 ()
let read_time = S.option Db_time.scalar
let id = Q.column table "id" S.int64
let recipient_id = Q.column table "recipient_id" S.int64
let occurrence_id = Q.column table "occurrence_id" S.int64
let delivery_id = Q.column table "delivery_id" S.int64
let request_id = Q.column table "request_id" request_text
let public_id = Q.column table "public_id" public_text
let content = Q.column table "content" content_text
let delivered_ms = Q.column table "delivered_ms" read_time
let read_ms = Q.column table "read_ms" read_time
