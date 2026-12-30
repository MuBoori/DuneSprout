open Framework_db
val table : Query.table
val public_text : string Sql_type.scalar
val request_text : string Sql_type.scalar
val content_text : string Sql_type.scalar
val read_time : Db_time.t option Sql_type.scalar
val id : int64 Query.column
val recipient_id : int64 Query.column
val occurrence_id : int64 Query.column
val delivery_id : int64 Query.column
val request_id : string Query.column
val public_id : string Query.column
val content : string Query.column
val delivered_ms : Db_time.t option Query.column
val read_ms : Db_time.t option Query.column
