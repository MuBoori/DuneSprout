type column
type action
val id : string -> column
val column : ?unique:bool -> string -> 'a Sql_type.scalar -> column
val key_column : 'k Query.Key.t -> column
val reference : int64 Query.column -> parent:int64 Query.Key.t -> column
val optional_reference : int64 option Query.column -> parent:int64 Query.Key.t -> column
module Default : sig
  (** Build a table-owned column with a checked, constant default. *)
  val column : ?unique:bool -> 'a Query.column -> 'a -> column

  (** Generate a PostgreSQL installation incarnation when the row is inserted.
      Requires a non-null TEXT field bounded to 36 bytes. *)
  val incarnation : string Query.column -> column
  val set : 'a Query.column -> 'a -> action
  val drop : 'a Query.column -> action
end

module Check : sig
  type comparison = Eq | Ne | Lt | Le | Gt | Ge
  type expression
  type t

  (** Predicates use SQL three-valued logic. A CHECK rejects false. Use
      [is_not_null] to exclude NULL. A comparison to a literal [None] is rejected. *)
  val value : 'a Query.column -> comparison -> 'a -> expression
  val columns : 'a Query.column -> comparison -> 'a Query.column -> expression
  val is_null : 'a option Query.column -> expression
  val is_not_null : 'a option Query.column -> expression
  val and_ : expression -> expression -> expression
  val or_ : expression -> expression -> expression

  (** Up to 64 leaves and one MiB of expression text from the same table. *)
  val make : name:string -> expression -> t
  val add : ?validation:[ `Immediately | `After_backfill ] -> t -> action
  val validate : t -> action
  val drop : t -> action
end

module Unique : sig
  type field = Field : 'a Query.column -> field
  type t

  (** The first column determines the table. Up to 31 further distinct columns
      can participate. PostgreSQL treats NULLs as distinct by default. *)
  val make : ?nulls:[ `Distinct | `Not_distinct ] -> name:string ->
    'a Query.column -> field list -> t
  val add : t -> action
  val drop : t -> action
end

module Foreign_key : sig
  type t
  type timing = Not_deferrable | Initially_immediate | Initially_deferred
  type referential_action = Restrict | No_action | Cascade | Set_null | Set_default
  type part
  val pair : 'a Query.column -> parent:'a Query.column -> part
  val optional_child : 'a option Query.column -> parent:'a Query.column -> part
  val optional_parent : 'a Query.column -> parent:'a option Query.column -> part
  val composite : name:string -> parent:Unique.t -> part -> part list -> t
  val required : name:string -> int64 Query.column -> parent:int64 Query.Key.t -> t
  val optional : name:string -> int64 option Query.column -> parent:int64 Query.Key.t -> t
  val add : ?validation:[ `Immediately | `After_backfill ] -> t -> action

  (** Both parent operations default to [Restrict]. [Set_null] requires every
      referenced child column to be nullable. PostgreSQL checks the resulting
      rows and defaults when a parent operation executes. *)
  val with_actions : on_delete:referential_action -> on_update:referential_action -> t -> t

  val add_with_timing : ?validation:[ `Immediately | `After_backfill ] -> timing:timing -> t -> action

  (** Alter check timing in place. The constraint's referential actions and
      existing validation state are preserved. *)
  val set_timing : t -> timing -> action
  val validate : t -> action
  val drop : t -> action
end
val time_column : ?initial:[ `Epoch ] -> Db_time.t Query.column -> column
val optional_time_column : Db_time.t option Query.column -> column
val seed_int64_row : Query.table -> (int64 Query.column * int64) list -> action
val create_table : Query.table -> column list -> action

(** Account-private tables. Create after fw_accounts and before their children.
    Each table gets an identity id, a required owner_id referencing fw_accounts,
    and a unique (owner_id,id). Each (column,parent) declares a generated bigint
    referencing the parent within the same owner. Only optional links allow NULL.
    Supply only additional fields. Table names allow 53 bytes and links 54
    including any suffix, to leave room for constraint prefixes.
    This enforces integrity. Still authorize and scope every query. *)
module Owner_scoped : sig
  val owner_id : Query.table -> int64 Query.column
  val row_id : Query.table -> int64 Query.column

  (** Bind the owner from an authorized recipient grant on every execution.
      [select] returns (id, fields) in ascending ID order. [find] takes
      (owner, id) and projects only the requested fields. *)
  val count : Query.table -> (int64, int64, [`One]) Query.t
  val select : Query.table -> 'a Query.row -> limit:int ->
    (int64, int64 * 'a, [`Zero | `One | `Many]) Query.t
  val find : Query.table -> 'a Query.row ->
    (int64 * int64, 'a, [`Zero | `One]) Query.t

  (** Inserts return the generated ID. Identity fields cannot be supplied as
      data. Both columns must belong to the same table and be distinct. *)
  val insert : 'a Query.column -> (int64 * 'a, int64, [`One]) Query.t
  val insert_pair : 'a Query.column -> 'b Query.column ->
    (int64 * ('a * 'b), int64, [`One]) Query.t

  (** Bind ((owner, id), (expected, replacement)). Nullable values compare
      null-safely. Require exactly one changed row before committing. *)
  val compare_and_set : 'a Query.column ->
    ((int64 * int64) * ('a * 'a), unit, [`Zero]) Query.t

  val create : ?belongs_to:(string * Query.table) list ->
    ?optional:(string * Query.table) list -> Query.table -> column list -> action list
end

val drop_table : Query.table -> action
val rename_table : Query.table -> to_:Query.table -> action
val rename_column : 'a Query.column -> to_:'a Query.column -> action

(** Add one to 32 distinct columns in one ALTER TABLE statement. Table-owned
    definitions must belong to the given table. *)
val add_columns : Query.table -> column -> column list -> action

val add_column : Query.table -> column -> action

type field = Unique.field = Field : 'a Query.column -> field

(** Drop up to 32 distinct columns of the first column's table in one ALTER
    TABLE. External dependencies on any selected column block the whole action. *)
val drop_columns : 'a Query.column -> field list -> action

val drop_column : 'a Query.column -> action
(** Drops the column with RESTRICT. PostgreSQL also removes indexes and table
    constraints belonging to that column. External dependencies block the drop. *)

(** Change the nullability of one column. Both descriptors must identify the
    same table and column, with matching scalar bounds. *)
val set_not_null : 'a option Query.column -> to_:'a Query.column -> action
val drop_not_null : 'a Query.column -> to_:'a option Query.column -> action

(** Widen a standalone, non-generated PostgreSQL INTEGER column in place.
    The source and destination must name the same column. The live column
    must match the declared type and nullability. *)
val widen_integer : int32 Query.column -> to_:int64 Query.column -> action
val widen_optional_integer : int32 option Query.column -> to_:int64 option Query.column -> action

(** Convert a standalone BIGINT column to INTEGER under the table lock.
    PostgreSQL rejects an out-of-range stored value. Drop a live default
    explicitly and set its typed replacement in the same migration. *)
val narrow_integer : int64 Query.column -> to_:int32 Query.column -> action
val narrow_optional_integer : int64 option Query.column -> to_:int32 option Query.column -> action

module Index : sig
  type t

  (** Declare a public-table B-tree with 1..32 distinct columns, in the
      given order. Each [Query.asc] or [Query.desc] must belong to the first
      term's table. PostgreSQL uses its default NULL placement per direction. *)
  val make : ?unique:bool -> name:string -> Query.order -> Query.order list -> t
  val add : t -> action
  val drop : t -> action

  (** Rename a standalone index without rebuilding it. Both definitions must
      identify the same public table and ordered keys. Constraint-owned indexes
      are refused. A foreign key may reference the standalone index. *)
  val rename : t -> to_:t -> action

  (** Fixed catalog and DDL rendering for the reviewed concurrent migration runner. *)
  module Online : sig
    val name : t -> string
    val lock_table_sql : t -> string
    val guard_table_sql : t -> string
    val create_sql : t -> string
    val observe_sql : t -> string
  end

end

(** Explicit migration-owner provisioning of the approved pgvector release. *)
module Vector : sig
  val provision : Vector.approval -> action list
  val grant_usage : login:string -> action
  val column : Vector.column -> column
  val hnsw : name:string -> metric:Vector.metric -> Vector.column -> action

  (** Drop the matching standalone index with RESTRICT in a migration transaction. *)
  val drop_hnsw : name:string -> metric:Vector.metric -> Vector.column -> action
end

(** A PostgreSQL GIN expression index using the query's text search configuration. *)
module Full_text_index : sig
  type t
  val make : name:string -> Query.Full_text.t -> t
  val add : t -> action
  val drop : t -> action
end

(** A standalone PostgreSQL GIN index on the same column used by a bound JSONB predicate. *)
module Jsonb_index : sig
  type t
  type opclass =
    | Jsonb_ops (** Key existence and containment. *)
    | Jsonb_path_ops (** Containment. *)

  val make : name:string -> opclass:opclass -> Query.Jsonb.source -> t
  val add : t -> action
  val drop : t -> action
end

val create_index : ?unique:bool -> name:string -> Query.table -> string list -> action
val drop_index : string -> action
val sql : action -> string

(** Opt-in metadata and trigger for versioned model tables. Register the
    shared [authority] once per database and [track] once per protected table. *)
module Model_v1 : sig
  type t
  val declare : Query.table -> t
  val declare_soft_delete : Query.table -> t
  val table : t -> Query.table
  val soft_delete : t -> bool
  val columns : t -> column list
  val authority : action list
  val track : t -> action
  val read_grant : login:string -> t -> action
  val tombstone_grant : login:string -> t -> action
  val permanent_delete_grant : login:string -> t -> action
  val reserved : Identifier.t -> bool
end

(** Explicit migration and grant for locking reads on an otherwise read-only
    relation. The installed column is non-null and can only hold zero. *)
module Row_lock : sig
  type t
  val declare : Query.table -> name:string -> t
  val column : t -> column
  val grant : login:string -> t -> action
end

(** Versioned DDL for shared tables owned by distinct tenant logins. *)
module Tenant_v1 : sig
  type field = Field : 'a Query.column -> field
  type t
  val layout : id:int64 Query.column -> tenant:int64 Query.column ->
    insert:field list -> update:field list -> t

  (** Apply the same tenant policy to an explicitly provisioned partitioned
      parent. Bounded update and delete also require a partitioned target. *)
  val partitioned_layout : id:int64 Query.column -> tenant:int64 Query.column ->
    insert:field list -> update:field list -> t
  val is_partitioned : t -> bool

  val table : t -> Query.table
  val permits_insert : t -> 'a Query.column -> bool
  val permits_update : t -> 'a Query.column -> bool
  val permits_batch_insert : t -> (int64 * 'p) Query.batch_insert -> bool
  val permits_upsert : t -> (int64 * 'p) Query.batch_upsert -> bool
  val permits_batch_update : t -> (int64,'p) Query.batch_update -> bool
  val permits_batch_delete : t -> int64 Query.batch_delete -> bool
  val identity_name : t -> string
  val tenant_name : t -> string
  val authority : action list
  val tenant_reference : int64 Query.column -> column
  val protect : t -> action list
  val unique : t -> name:string -> field list -> action
  val reference : child:t -> column:int64 Query.column -> parent:t -> action
  val grants : login:string -> t -> action list
end

(** Opt-in PostgreSQL boundary for a verified account using a shared data
    login and a separately credentialed attestation issuer. Provision both
    named roles before applying [provision]. *)
module Shared_tenant_v1 : sig
  val authority : action list
  val provision : action list
  val protect : Tenant_v1.t -> action list
  val grants : Tenant_v1.t -> action list
  val read_grants : Tenant_v1.t -> Tenant_v1.field list -> action list
  val soft_delete_grants : Tenant_v1.t -> Model_v1.t -> action list
end

(** Privileged migration actions for an existing, drained PostgreSQL cache outbox. *)
module Cache_outbox_v2 : sig
  val isolate : action list
  val enroll : login:string -> namespace:string -> action
  val revoke : login:string -> action
end
