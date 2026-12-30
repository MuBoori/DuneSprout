(** Model and fixed v1 policy for reviewed account libraries. *)
open Framework_db

module Email : sig
  type t
  val of_string : string -> t option
  val to_string : t -> string
end

val email_text : string Sql_type.scalar
val verifier_text : string Sql_type.scalar
val valid_digest : string -> bool
val successor : int64 -> (int64, Error.t) result
val valid_session_generation : account_id:int64 option -> generation:int64 -> bool
val valid_session_times : opened:Db_time.t -> observed:Db_time.t -> idle_end:Db_time.t ->
  absolute_end:Db_time.t -> bool

module Account : sig
  val table : Query.table
  val id : int64 Query.column
  val by_id : int64 Query.Key.t
  val email : string Query.column
  val by_email : string Query.Key.t
  val verifier : string Query.column
  val active : bool Query.column
  val generation : int64 Query.column
  val credential_revision : int64 Query.column
  val lock_slot : int64 Query.column
end

module Session : sig
  val table : Query.table
  val id : int64 Query.column
  val by_id : int64 Query.Key.t
  val digest : string Query.column
  val by_digest : string Query.Key.t
  val csrf_digest : string Query.column
  val account_id : int64 option Query.column
  val generation : int64 Query.column
  val revision : int64 Query.column
  val opened : Db_time.t Query.column
  val observed : Db_time.t Query.column
  val idle_end : Db_time.t Query.column
  val absolute_end : Db_time.t Query.column
end

module Session_gate : sig
  val table : Query.table
  val key : int64 Query.column
  val by_key : int64 Query.Key.t
  val version : int64 Query.column
  val capacity : int64 Query.column
  val physical : int64 Query.column
  val floor : Db_time.t Query.column
end

type quota_tables = private {
  gate : Query.table;
  gate_id : int64 Query.column;
  gate_key : int64 Query.Key.t;
  generation : int64 Query.column;
  physical : int64 Query.column;
  capacity : int64 Query.column;
  width_ms : int64 Query.column;
  global_limit : int64 Query.column;
  peer_limit : int64 Query.column;
  identifier_limit : int64 Query.column;
  floor : Db_time.t Query.column;
  buckets : Query.table;
  key : string Query.column;
  by_key : string Query.Key.t;
  attempts : int64 Query.column;
  expires : Db_time.t Query.column;
}

val form_tables : quota_tables
val login_tables : quota_tables
val recovery_request_tables : quota_tables
val recovery_redeem_tables : quota_tables
val registration_request_tables : quota_tables
val registration_verify_tables : quota_tables

module Policy : sig
  type quota = private {
    generation : int64;
    capacity : int;
    width_ms : int64;
    global_limit : int;
    peer_limit : int;
    identifier_limit : int;
    sweep_size : int;
  }

  val form : quota
  val login : quota
  val recovery_request : quota
  val recovery_redeem : quota
  val registration_request : quota
  val registration_verify : quota
  val session_version : int64
  val session_capacity : int64
  val gate_id : int64
  val anonymous_idle : Db_time.span
  val anonymous_absolute : Db_time.span
  val authenticated_idle : Db_time.span
  val authenticated_absolute : Db_time.span
end
