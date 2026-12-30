open Framework_db
module Columns : sig
  val operation_key : string Sql_type.scalar
  val job_name : string Sql_type.scalar
  val payload : string Sql_type.scalar
  module Gate : sig
    val table : Query.table
    val gate_key : int64 Query.column
    val physical : int64 Query.column
    val floor_ms : Db_time.t Query.column
  end
  module Job : sig
    val table : Query.table
    val id : int64 Query.column
    val op_key : string Query.column
    val job_name : string Query.column
    val version : int64 Query.column
    val payload : string Query.column
    val active : bool Query.column
    val state : int64 Query.column
    val attempt : int64 Query.column
    val reason : int64 Query.column
    val lock_slot : int64 Query.column
    val floor_ms : Db_time.t Query.column
    val next_ms : Db_time.t Query.column
  end
end

module Routing : sig
  val scalar : string Sql_type.scalar
  val queue : string Query.column
  val install : Schema.action list
  val chain_install : Schema.action list
  val batch_install : Schema.action list
  val for_job : Postgres.Work.access -> int64 -> (Queue_declaration.Queue.t, Error.t) result
end

(** Optional versioned correlation storage for reviewed queue compositions. *)
module Trace : sig
  val install : Schema.action list
  val uninstall : Schema.action

  val attach : Postgres.Work.access -> job:int64 -> Framework_core.Trace_id.t -> (unit, Error.t) result
  val find : Postgres.Work.access -> job:int64 -> (Framework_core.Trace_id.t option, Error.t) result
end

(** Reviewed queue producer and worker storage. Optional outside unique jobs. *)
module Unique : sig
  val install : Schema.action list
  type held
  val owner : Postgres.Work.access -> name:string -> version:int64 ->
    Queue_declaration.Uniqueness_scope.t -> (int64 option,Error.t) result
  val attach : Postgres.Work.access -> job:int64 -> name:string -> version:int64 ->
    Queue_declaration.Uniqueness_scope.t -> (unit,Error.t) result
  val hold : Postgres.Work.access -> job:int64 -> name:string -> version:int64 ->
    expected_scope:Queue_declaration.Uniqueness_scope.t option -> (held,Error.t) result
  val release : Postgres.Work.access -> held -> (unit,Error.t) result
end

(** Optional immutable chain membership installed before enabling chain jobs. *)
module Chain : sig
  val install : Schema.action list

  (** Forward migration enabling callback-bearing plans. Existing step-only
      memberships and already deployed grants are preserved. *)
  val callbacks_install : Schema.action list

  type member = {length:int; plan_identity:string}
  type layout = {member:member; on_success:bool; on_failure:bool}
  val attach : Postgres.Work.access -> job:int64 -> length:int -> plan_identity:string ->
    (unit, Error.t) result
  val attach_with_callbacks : Postgres.Work.access -> job:int64 -> length:int -> plan_identity:string ->
    on_success:bool -> on_failure:bool -> (unit, Error.t) result
  val find : Postgres.Work.access -> job:int64 -> (member, Error.t) result
  val find_layout : Postgres.Work.access -> job:int64 -> (layout, Error.t) result

  val attach_routed : Postgres.Work.access -> job:int64 -> length:int -> plan_digest:string ->
    destination:Queue_declaration.Queue.t -> on_success:bool -> on_failure:bool -> (unit, Error.t) result
  val find_routed_layout : Postgres.Work.access -> job:int64 ->
    (layout * Queue_declaration.Queue.t, Error.t) result
end

(** Durable progress storage for the reviewed batch producer and worker. *)
module Job_batch : sig
  type progress = {succeeded:int; failed:int; cancelled:int}
  type header = {
    key:Queue_declaration.Batch_key.id;
    identity:string;
    members:int;
    jobs:(int * int64) list;
    progress:progress;
  }
  val install : Schema.action list
  val is_routed : header -> bool
  val routed_identity : digest:string -> (string * int * Queue_declaration.Queue.t) list -> string
  val routed_member : header -> int -> (string * (string * int * Queue_declaration.Queue.t), Error.t) result
  val pending : header -> int
  val job : header -> int -> int64 option
  val callback : header -> int option
  val same_plan : header -> header -> bool
  val reserve : Postgres.Work.access -> (bool, Error.t) result
  val get : Postgres.Work.access -> Queue_declaration.Batch_key.id -> (header option, Error.t) result
  val hold : Postgres.Work.access -> Queue_declaration.Batch_key.id -> (header option, Error.t) result
  val create : Postgres.Work.access -> key:Queue_declaration.Batch_key.id -> identity:string ->
    members:int -> jobs:(int * int64) list -> (header, Error.t) result
  val settle_member : Postgres.Work.access -> header -> successful:bool -> (header, Error.t) result
  val cancel_pending : Postgres.Work.access -> header -> (header, Error.t) result
  val retire : Postgres.Work.access -> header -> (bool, Error.t) result
end
