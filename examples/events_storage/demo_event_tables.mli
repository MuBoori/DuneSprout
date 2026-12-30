open Framework_db
val event_key : string Sql_type.scalar
val name : string Sql_type.scalar
val short_text : string Sql_type.scalar

module Gate : sig
  val table : Query.table
  val gate_key : int64 Query.column
  val retained : int64 Query.column
end
module Occurrence : sig
  val table : Query.table
  val id : int64 Query.column
  val event_key : string Query.column
  val event_name : string Query.column
  val event_version : int64 Query.column
  val payload : string Query.column
  val plan_version : int64 Query.column
  val plan_count : int64 Query.column
end
module Delivery : sig
  val table : Query.table
  val id : int64 Query.column
  val occurrence_id : int64 Query.column
  val slot : int64 Query.column
  val ordinal : int64 Query.column
  val listener_name : string Query.column
  val listener_version : int64 Query.column
  val job_name : string Query.column
  val job_version : int64 Query.column
  val op_key : string Query.column
  val original_job_id : int64 Query.column
  val pruned_job_id : int64 option Query.column
end
module Request : sig
  val table : Query.table
  val id : int64 Query.column
  val occurrence_id : int64 Query.column
end
module type Projection = sig
  val table : Query.table
  val id : int64 Query.column
  val delivery_id : int64 Query.column
  val report_id : int64 Query.column
end
module Index : Projection
module Audit : Projection
module Receipt : sig
  val table : Query.table
  val id : int64 Query.column
  val delivery_id : int64 Query.column
end
