open Framework_db
val mode : string Sql_type.scalar
module Item : sig
  val table : Query.table
  val id : int64 Query.column
  val op_key : string Query.column
  val original_job_id : int64 Query.column
  val mode : string Query.column
  val requested_delay_ms : int64 Query.column
  val pruned_job_id : int64 option Query.column
end
module Receipt : sig
  val table : Query.table
  val id : int64 Query.column
  val work_item_id : int64 Query.column
end
