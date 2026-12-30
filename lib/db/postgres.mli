type runtime
type migration
type 'role session
type pool
type database_authority
module Config : sig
  type 'role t
  val supported_server_version : int -> bool
  (** PostgreSQL server_version_num against the dated security baseline.
      New major versions require qualification before being accepted. *)

  (** All connection constructors require a canonical absolute socket directory owned by
      the effective OS user with no group or other access. Parent paths are operator-controlled. *)
  val runtime : ?max_connections:int -> ?max_waiting:int -> ?checkout_timeout:float ->
    ?statement_timeout_ms:int -> ?lock_timeout_ms:int -> uri:string -> unit -> (runtime t, Error.t) result

  (** Read-only runtime pool capacities. *)
  val max_connections : runtime t -> int
  val max_waiting : runtime t -> int

  (** Split a runtime configuration's connection and waiting budgets across 1 to 4
      workers, preserving both totals. Each budget is split by quotient and
      remainder, with extra slots assigned to the first workers in list order.
      Return [Error Error.Invalid_config] if [parts] is outside this range or
      exceeds the connection budget. This operation performs no I/O and preserves
      the endpoint, login policy, timeouts and private socket checks. *)
  val partition_runtime : parts:int -> runtime t -> (runtime t list, Error.t) result

  (** Locally operated demo using a named login and a private socket directory
      owned by the current effective user. The adapter rechecks the directory
      before connecting or lending an idle connection. The operator controls its parent path. *)
  val local_runtime : user:string -> uri:string -> unit -> (runtime t, Error.t) result
  val migration : ?statement_timeout_ms:int -> ?lock_timeout_ms:int ->
    uri:string -> unit -> (migration t, Error.t) result

  (** Migration owner connection on a private, current-user-owned directory.
      Rechecks the directory before connecting. The operator controls its parent path. *)
  val local_migration : uri:string -> unit -> (migration t, Error.t) result
  val lock_timeout_ms : migration t -> int

  val pin_socket_directory : 'a t -> (unit -> bool) option
  (** Capture the configured private directory identity for trusted operations
      spanning multiple independently opened connections. *)

  (** Compare the normalized configured local socket directory, effective port
      and database name. This check opens no connection and ignores login
      credentials. Alternate socket paths are distinct bindings. *)
  val same_database : 'a t -> 'b t -> bool

  (** Compare the parsed runtime login to an expected name without connecting. *)
  val uses_login : user:string -> runtime t -> bool

  (** Bind a dedicated local login to the same database and retain the primary
      runtime's connection, checkout, statement and lock limits. *)
  val local_runtime_like : primary:runtime t -> user:string -> uri:string -> unit ->
    (runtime t, Error.t) result
end

(** The configured database binding, without login credentials or a usable
    connection. Trusted adapters can compare it across dedicated roles. *)
val database_authority : pool -> database_authority
val matches_database_authority : pool -> database_authority -> bool

val with_pool : stdenv:Caqti_eio.stdenv -> runtime Config.t -> (pool -> ('a, Error.t) result) -> ('a, Error.t) result
val use : pool -> (runtime session -> ('a, Error.t) result) -> ('a, Error.t) result
val with_connection : stdenv:Caqti_eio.stdenv -> 'role Config.t -> ('role session -> ('a, Error.t) result) -> ('a, Error.t) result
val find : 'role session -> ('p, 'r, [`One]) Query.t -> 'p -> ('r, Error.t) result
val find_opt : 'role session -> ('p, 'r, [`Zero | `One]) Query.t -> 'p -> ('r option, Error.t) result
val collect : 'role session -> ('p, 'r, [`Zero | `One | `Many]) Query.t -> 'p -> ('r list, Error.t) result

(** Paired pools for reviewed two-worker composition. *)
module Domain_pools : sig
  type slot

  (** Validate the private runtime login through one ordinary connection and
      close it before returning. Split one configuration's connection and waiter
      limits across two slots; the first receives any remainder. Requires at
      least two connections. Other configurations and independently prepared
      pairs have independent budgets. *)
  val prepare : stdenv:Caqti_eio.stdenv -> runtime Config.t -> (slot * slot, Error.t) result

  (** Claim a slot once and create its pool on the calling domain. Verify a
      checkout before running the callback. A failed or cancelled startup also
      consumes the slot; later claims return [Error.Closed]. The ordinary pool
      lifetime and domain checks apply. *)
  val with_pool : stdenv:Caqti_eio.stdenv -> slot -> (pool -> ('a, Error.t) result) ->
    ('a, Error.t) result
end

module Recent_password_adapter : sig
  (** Reviewed account bootstrap only. Checks the dedicated login's fixed
      receipt privileges through PostgreSQL without writing any rows. *)
  val can_attest : runtime session -> (bool, Error.t) result
end

module Audit_adapter : sig
  (** Reviewed audit store only. On the caller's transaction, check that the
      session login is [framework_audit_writer] (respectively
      [framework_audit_reader]) acting as itself, can log in, has none of
      the role attributes [SUPERUSER], [CREATEDB], [CREATEROLE],
      [REPLICATION] and [BYPASSRLS] nor [CREATE] on the current database, and
      holds exactly the audit privileges: the writer [INSERT] plus
      [SELECT (position, phase, trace, message_version, "grant")] on
      [public.fw_audit_entry], [SELECT] plus
      [UPDATE (position, last_signature, last_time_ms)] on
      [public.fw_audit_head] and [INSERT] plus [SELECT ("grant", position)]
      on [public.fw_operator_grant_use] (audit store v2, required for the
      writer); the reader [SELECT] on all three (the use table is absent from
      a v1 store, which the reader may still read). Any other table or
      column privilege on them, any grant option, any privilege on a table,
      view or sequence in another non-system schema, membership in any role
      (privileges reachable through [SET ROLE] are not inherited and are
      invisible to the privilege functions), and [EXECUTE] on a
      [SECURITY DEFINER] function outside [pg_catalog] and
      [information_schema] fail the check. Outside relations, owning a large
      object, any large-object privilege granted to the login or to PUBLIC,
      [lo_compat_privileges] on, and [USAGE] on a foreign-data wrapper or
      foreign server also fail it. Privileges in other databases are not
      checked. Writes no rows. *)
  val writer_exact : runtime session -> (bool, Error.t) result
  val reader_exact : runtime session -> (bool, Error.t) result

  (** The writer half of [writer_exact] without the privileges the writer
      must hold: the same login, identity, membership, function, schema,
      large-object and foreign-data checks, audit store v2 present, and no
      privilege beyond the exact set (any other table or column privilege on
      the three audit tables, any grant option, any privilege on another
      relation). A writer that lacks some of the exact set passes the probe,
      but the repair intent's own statements still need every writer
      privilege except [SELECT (phase, trace, "grant")] on
      [public.fw_audit_entry] and [SELECT (position)] on
      [public.fw_operator_grant_use]: those are the only gaps
      [audit:upgrade] can repair. For [audit:upgrade] over a store whose writer grants predate a
      privilege the checkout now requires. Writes no rows. *)
  val writer_bounded : runtime session -> (bool, Error.t) result

  (** [writer_bounded] for the role [framework_audit_writer] by name, from a
      migration transaction: the session identity terms name the writer and
      the current-user-equals-session-user term is dropped; every privilege
      term is the same, including the role-attribute, login and database
      [CREATE] terms, which the runtime checkout applies only to its own
      session login. Sees the transaction's own uncommitted grants. *)
  val writer_bounded_named : migration session -> (bool, Error.t) result

  (** Before installation: the same identity, membership, function and schema
      checks and no privilege at all on any table, view or sequence in a
      non-system schema other than [public.fw_audit_entry] and
      [public.fw_audit_head]. An existing store is refused by the
      installation itself ([store_absent]). *)
  val writer_unbound : runtime session -> (bool, Error.t) result
  val reader_unbound : runtime session -> (bool, Error.t) result

  (** Neither [public.fw_audit_entry] nor [public.fw_audit_head] exists. *)
  val store_absent : migration session -> (bool, Error.t) result

  (** From the catalog, needing no privilege on the store: [public.fw_audit_entry]
      exists and [public.fw_operator_grant_use] does not, so the store
      predates [add_operator_grants]. *)
  val store_v1 : 'role session -> (bool, Error.t) result

  (** Database wall time ([clock_timestamp()]) in epoch milliseconds, on
      the installing or upgrading transaction. *)
  val clock_ms : migration session -> (int64, Error.t) result

  (** On the installing transaction, apply exactly the grants of
      [config/postgresql/audit-grants.sql]. Fails if either login is absent. *)
  val grant_store : migration session -> (unit, Error.t) result
end

module Monitor_adapter : sig
  (** Reviewed monitoring composition only ([ops:status]). One repeatable-read,
      read-only transaction first checks that the session login is [framework_monitor]
      acting as itself, with the audit logins' identity, membership,
      [SECURITY DEFINER] and schema checks, and that it holds exactly
      [USAGE] on schema [public] and column [SELECT] on [public.fw_jobs]
      ([state], [next_ms]) and, when the audit store exists, on
      [public.fw_audit_head] ([position], [capacity]) and
      [public.fw_audit_entry] ([position], [phase], [trace]). Any other
      privilege on a relation in a non-system schema, any grant option and any
      missing column grant fail with [Unsafe_role], and so do a large object
      the login owns or that grants it or PUBLIC any privilege,
      [lo_compat_privileges] on, and [USAGE] on a foreign-data wrapper or
      foreign server. Privileges in other databases are not checked. It then
      reads fixed bounded aggregates from the same snapshot; a head outside
      [0 <= position <= capacity <= 1048576] fails with [Invalid_data].
      Writes no rows. *)
  type queue = {
    waiting : int64;         (** Phase waiting, due or delayed. *)
    leased : int64;          (** Leased and not yet expired. *)
    expired_leases : int64;  (** Leased with the lease expiry reached. *)
    failed : int64;          (** Rejected, exhausted or quarantined (retained). *)
    oldest_waiting_ms : int64 option;
      (** Database time minus the earliest availability of a due waiting job;
          [None] when no waiting job is due. *)
  }

  (** [unresolved_intents] counts intent entries without a later outcome entry
      with the same trace. *)
  type audit = {head_position : int64; capacity : int64; remaining : int64; unresolved_intents : int64}

  (** [audit] is [None] when the audit store is not installed. *)
  type status = {database_time_ms : int64; queue : queue; audit : audit option}

  val status : runtime session -> (status, Error.t) result
end

module Catalog : sig
  type column = private {name:string; type_schema:string; type_name:string; column_not_null:bool}

  type table_page = private {tables:Identifier.t list; next_after:Identifier.t option}

  (** Each check uses the runtime role's current schema USAGE and column SELECT
      grants on a public ordinary or partitioned table. An absent or invisible
      object yields [false]. A table is visible through any selectable column. *)
  val has_table : runtime session -> Identifier.t -> (bool, Error.t) result
  val has_column : runtime session -> Identifier.t -> Identifier.t -> (bool, Error.t) result

  (** Check up to 1,600 supplied column names in one statement. Duplicates
      count once. An empty list tests whether the table is visible. *)
  val has_columns : runtime session -> Identifier.t -> Identifier.t list -> (bool, Error.t) result

  (** List up to 32 addressable public tables with at least one selectable column.
      The exclusive lower bound uses bytewise name ordering. Grants are checked on each call. *)
  val tables : ?after:Identifier.t -> runtime session -> (table_page, Error.t) result

  (** Inspect the selectable columns of an ordinary or partitioned table in public.
      Returns Not_found for both absent and invisible tables. Refuses more than 256
      visible columns. [column_not_null] is the PostgreSQL attribute flag. *)
  val columns : runtime session -> Identifier.t -> (column list, Error.t) result

  module Column_cursor : sig
    type t
    val of_string : string -> t option
    val to_string : t -> string
  end

  type column_page = private {columns:column list; next_column:Column_cursor.t option}

  (** Return up to 64 currently selectable columns in bytewise name order.
      The cursor is an exclusive lower bound. Absent or inaccessible tables
      yield an empty page. Each call observes current grants and names. *)
  val columns_page : ?after:Column_cursor.t -> runtime session -> Identifier.t -> (column_page, Error.t) result

  (** Test a valid, ready and live physical index by name on the specified
      public ordinary or partitioned table. Require current schema USAGE.
      Simple indexes require SELECT on every key and INCLUDE column.
      Expressions and predicates require table-level SELECT. Absent or
      inaccessible indexes return [false]. *)
  val has_index : runtime session -> Identifier.t -> Identifier.t -> (bool, Error.t) result

  (** An exclusive index-name cursor, limited to 63 UTF-8 bytes without NUL. *)
  module Index_cursor : sig
    type t
    val of_string : string -> t option
    val to_string : t -> string
  end

  type index_info = private {index_name:string; is_unique:bool; is_primary:bool}
  type index_page = private {indexes:index_info list; next_index:Index_cursor.t option}

  (** Up to 64 visible indexes in bytewise name order, including quoted names.
      Uses the same privilege and physical validity checks as [has_index]. *)
  val indexes_page : ?after:Index_cursor.t -> runtime session -> Identifier.t -> (index_page, Error.t) result
end

(** Continue a declared keyset within the same pool, or the same direct
    connection. Closed access is rejected before validating the cursor. *)
val page : ?after:('p, 'k) Query.Keyset.cursor -> 'role session -> ('p, 'k, 'r) Query.Keyset.t ->
  'p -> (('r, ('p, 'k) Query.Keyset.cursor) Query.Keyset.page, Error.t) result
val navigate : ?cursor:('p, 'k) Query.Keyset.navigation -> 'role session -> ('p, 'k, 'r) Query.Keyset.t ->
  'p -> (('r, ('p, 'k) Query.Keyset.navigation) Query.Keyset.window, Error.t) result
val paginate : 'role session -> ('p, 'r) Query.Pagination.t -> 'p -> Query.Pagination.request ->
  ('r Query.Pagination.counted, Error.t) result
val simple_paginate : 'role session -> ('p, 'r) Query.Pagination.t -> 'p -> Query.Pagination.request ->
  ('r Query.Pagination.simple, Error.t) result

(** Execute one atomic INSERT with at most 64 parameter positions across all rows.
    An empty batch returns zero. A suppressed insert rolls the batch back. *)
val insert_batch : 'role session -> 'p Query.batch_insert -> 'p list -> (int, Error.t) result

(** Insert or update all rows in one statement. The 64-parameter budget applies
    across the batch. Duplicate arbiter keys, other constraints or a suppressed
    row fail the operation. A missing or deferrable arbiter is invalid configuration. *)
val upsert_batch : 'role session -> 'p Query.batch_upsert -> 'p list -> (int, Error.t) result

(** Mutate the exact batch of distinct stable keys in one statement. Empty
    input returns zero. Out-of-budget and duplicate keys return [Invalid_data].
    A missing, nonunique, invisible or changed key returns [Conflict] and
    rolls back the mutation. A success counts the requested rows. *)
val update_batch : 'role session -> ('k,'p) Query.batch_update -> 'k list -> 'p -> (int, Error.t) result
val delete_batch : 'role session -> 'k Query.batch_delete -> 'k list -> (int, Error.t) result
val exec : 'role session -> ('p, unit, [`Zero]) Query.t -> 'p -> (int, Error.t) result
type isolation = Read_committed | Repeatable_read | Serializable

(** Select isolation for this transaction only. The callback is invoked at most once. *)
val transaction_at : isolation -> 'role session -> (unit -> ('a, Error.t) result) -> ('a, Error.t) result

val transaction : 'role session -> (unit -> ('a, Error.t) result) -> ('a, Error.t) result

module Retry : sig
  type cause = Serialization_failure | Deadlock_detected
  type error = Failed of Error.t | Exhausted of {cause : cause; attempts : int}

  (** Run a standalone runtime transaction with 1 to 3 attempts, including the first.
      Each invocation gets a fresh scoped session at the selected isolation. Only
      PostgreSQL's confirmed serialization failure (40001) or deadlock (40P01)
      on this attempt can cause another invocation. Other returned errors, including
      uncertain commit, end the operation. Exceptions and cancellation propagate.

      The callback may run more than once. Confine business reads and writes to
      the supplied session. Perform external effects only after [Ok], and discard
      provisional results and generated IDs from failed attempts. Invalid bounds
      return [Failed Invalid_config] before checkout. Calling from within a
      transaction callback returns [Failed Nested_transaction]. *)
  val run : pool:pool -> isolation:isolation -> max_attempts:int ->
    (runtime session -> ('a, Error.t) result) -> ('a, error) result
end

val schema : migration session -> Schema.action -> (unit, Error.t) result

(** Explicit approved-extension reads under the selected runtime pool. *)
module Vector_read : sig
  type binding
  val bind : pool:pool -> Vector.approval -> Vector.search -> (binding,Error.t) result
  val nearest : binding -> Vector.value -> (Vector.hit list,Error.t) result
end

(** Trusted bootstrap supplies the primary pool and its physical standby pool.
    Fresh reads use the primary. May_lag reads require a server in recovery.
    Each operation checks the selected endpoint inside a read-only transaction. *)
module Tenant : sig
  type binding
  type access

  (** Trusted bootstrap pins one local login, expected durable tenant ID, and
      protected table. Each primary transaction rechecks all three after
      acquiring an ACCESS SHARE lock on the declared relation. *)
  val bind : pool:pool -> login:string -> tenant_id:int64 -> Schema.Tenant_v1.t -> (binding, Error.t) result
  val run : binding -> (access -> ('a, Error.t) result) -> ('a, Error.t) result

  (** Supply the remaining parameters of a statement on the registered table.
      The adapter binds its first parameter to the currently authorized tenant.
      Access is confined to the originating fiber and callback lifetime. *)
  val find : access -> (int64 * 'p, 'r, [`One]) Query.t -> 'p -> ('r, Error.t) result
  val find_opt : access -> (int64 * 'p, 'r, [`Zero | `One]) Query.t -> 'p -> ('r option, Error.t) result
  val collect : access -> (int64 * 'p, 'r, [`Zero | `One | `Many]) Query.t -> 'p -> ('r list, Error.t) result
  val page : ?after:(int64 * 'p, 'k) Query.Keyset.cursor -> access -> (int64 * 'p, 'k, 'r) Query.Keyset.t ->
    'p -> (('r, (int64 * 'p, 'k) Query.Keyset.cursor) Query.Keyset.page, Error.t) result
  val navigate : ?cursor:(int64 * 'p, 'k) Query.Keyset.navigation -> access -> (int64 * 'p, 'k, 'r) Query.Keyset.t ->
    'p -> (('r, (int64 * 'p, 'k) Query.Keyset.navigation) Query.Keyset.window, Error.t) result
  val paginate : access -> (int64 * 'p, 'r) Query.Pagination.t -> 'p -> Query.Pagination.request ->
    ('r Query.Pagination.counted, Error.t) result
  val simple_paginate : access -> (int64 * 'p, 'r) Query.Pagination.t -> 'p -> Query.Pagination.request ->
    ('r Query.Pagination.simple, Error.t) result
  val nearest_vector : access -> Vector.approval -> Vector.search -> Vector.value -> (Vector.hit list,Error.t) result
  val insert_batch : access -> (int64 * 'p) Query.batch_insert -> 'p list -> (int, Error.t) result
  val upsert_batch : access -> (int64 * 'p) Query.batch_upsert -> 'p list -> (int, Error.t) result
  val update_batch : access -> (int64,'p) Query.batch_update -> int64 list -> 'p -> (int, Error.t) result
  val delete_batch : access -> int64 Query.batch_delete -> int64 list -> (int, Error.t) result
  val exec : access -> (int64 * 'p, unit, [`Zero]) Query.t -> 'p -> (int, Error.t) result
end

module Read_router : sig
  type t

  (** Reads default to [Fresh] on the primary. With [May_lag], a standby can
      still honor a tenant binding whose revocation has yet to replay. *)
  type consistency = Fresh | May_lag
  val create : primary:pool -> standby:pool -> t

  (** Trusted connector composition. A source admits one runtime lease and
      holds it until the read and its transaction have finished. *)
  type source = {use : 'a. (runtime session -> ('a, Error.t) result) -> ('a, Error.t) result}
  val create_with_sources : primary:source -> standby:source -> t

  type fenced
  type fence
  type 'a confirmed = Fenced of 'a * fence | Committed_without_fence of 'a
  type fence_error = Fence_lag | Fence_refused | Read_failed of Error.t

  (** Trusted composition pins one writer to the reviewed physical lineage.
      Provision the bounded receiver observation and metadata grants first.
      Fences are local to this approved wrapper. *)
  val approve_fences : t -> writer:source -> system_identifier:string -> timeline:int64 ->
    (fenced, Error.t) result

  (** Invoke a typed write transaction on the approved primary. The same lease
      observes the writer database OID and the WAL flush position after
      confirmed COMMIT. A confirmation
      failure before COMMIT is an error. A failed WAL observation after
      confirmed COMMIT preserves the committed value without a fence.
      Cancellation and uncertain COMMIT follow ordinary transaction semantics.
      Use logged storage for changes that need replay. *)
  val write_fenced : fenced -> (runtime session -> ('a, Error.t) result) ->
    ('a confirmed, Error.t) result

  (** Read only on the configured standby. The physical recovery, lineage,
      database OID and replay checks precede the business statement on the same read-only
      transaction. A lagging or refused observation executes no business read.
      There is no wait, fallback or automatic retry. *)
  val find_after : fenced -> fence -> ('p, 'r, [`One]) Query.Read.t ->
    'p -> ('r, fence_error) result
  val find_opt_after : fenced -> fence -> ('p, 'r, [`Zero | `One]) Query.Read.t ->
    'p -> ('r option, fence_error) result
  val collect_after : fenced -> fence -> ('p, 'r, [`Zero | `One | `Many]) Query.Read.t ->
    'p -> ('r list, fence_error) result

  val create_with_admitted_standby : primary:pool -> database:string -> standby:source ->
    (t, Error.t) result
  (** Explicitly pair a local primary pool with an admitted standby for the
      same database. Standby reads recheck recovery before returning data. *)

  (** Reviewed standby sources use this fixed lookup on their leased session
      before dispatch. It requires the guard's internal identity setting. *)
  val check_standby_system : runtime session -> expected:string -> (unit, Error.t) result

  val find_standby_opt : source -> ('p, 'r, [`Zero | `One]) Query.Read.t ->
    'p -> ('r option, Error.t) result
  val collect_standby : source -> ('p, 'r, [`Zero | `One | `Many]) Query.Read.t ->
    'p -> ('r list, Error.t) result
  (** Execute only a typed read in a read-only transaction which confirms
      recovery before the query and before releasing its result. *)

  (** Check one configured source is a primary before the lookup, on the
      same connection in a read-only transaction. *)
  val find_primary_opt : source -> ('p, 'r, [`Zero | `One]) Query.Read.t ->
    'p -> ('r option, Error.t) result

  val find_primary_pair : source ->
    ('p, 'a, [`Zero | `One]) Query.Read.t -> 'p ->
    ('q, 'b, [`Zero | `One]) Query.Read.t -> 'q ->
    ('a option * 'b option, Error.t) result
  (** Read two bounded observations in the same verified-primary, repeatable
      read-only transaction. No standby selection or retry occurs. *)

  val find : ?consistency:consistency -> t -> ('p, 'r, [`One]) Query.Read.t ->
    'p -> ('r, Error.t) result
  val find_opt : ?consistency:consistency -> t -> ('p, 'r, [`Zero | `One]) Query.Read.t ->
    'p -> ('r option, Error.t) result
  val collect : ?consistency:consistency -> t -> ('p, 'r, [`Zero | `One | `Many]) Query.Read.t ->
    'p -> ('r list, Error.t) result

  (** Check an application marker and collect on the same verified primary in
      one repeatable read-only snapshot. A refused marker suppresses the
      collection and is returned with [None]. *)
  val collect_if : t -> admission:('p, 'id, [`Zero | `One]) Query.Read.t -> params:'p ->
    admit:('id option -> bool) -> ('q, 'r, [`Zero | `One | `Many]) Query.Read.t -> 'q ->
    ('id option * 'r list option, Error.t) result
  val page : ?consistency:consistency -> ?after:('p, 'k) Query.Keyset.cursor -> t -> ('p, 'k, 'r) Query.Keyset.t ->
    'p -> (('r, ('p, 'k) Query.Keyset.cursor) Query.Keyset.page, Error.t) result
  val navigate : ?consistency:consistency -> ?cursor:('p, 'k) Query.Keyset.navigation -> t -> ('p, 'k, 'r) Query.Keyset.t ->
    'p -> (('r, ('p, 'k) Query.Keyset.navigation) Query.Keyset.window, Error.t) result
  val paginate : ?consistency:consistency -> t -> ('p, 'r) Query.Pagination.t -> 'p -> Query.Pagination.request ->
    ('r Query.Pagination.counted, Error.t) result
  val simple_paginate : ?consistency:consistency -> t -> ('p, 'r) Query.Pagination.t -> 'p -> Query.Pagination.request ->
    ('r Query.Pagination.simple, Error.t) result
end

module Unit_of_work : sig
  type manager
  type t
  val run : manager -> (t -> ('a, Error.t) result) -> ('a, Error.t) result

  type fenced_manager

  (** Pin the writer pool already owned by the manager to the approved
      physical lineage. Repository joins require this exact pool. *)
  val approve_fences : manager -> router:Read_router.t -> system_identifier:string -> timeline:int64 ->
    (fenced_manager, Error.t) result

  (** Compose repository operations on one writer unit. The unit closes before
      COMMIT and expires even when the write returns no fence. A rejected join
      or failed joined callback vetoes commit even if its result is swallowed. *)
  val run_fenced : fenced_manager -> (t -> ('a, Error.t) result) ->
    ('a Read_router.confirmed, Error.t) result

  (** Run a typed repository lookup only on the approved standby. *)
  val find_opt_after : fenced_manager -> Read_router.fence -> ('p, 'r, [`Zero | `One]) Query.Read.t ->
    'p -> ('r option, Read_router.fence_error) result
end

(** Tenant-scoped lookups on an independently approved private PostgreSQL standby. *)
module Tenant_standby : sig
  type reader
  type t
  type fence
  type 'a confirmed = Fenced of 'a * fence | Committed_without_fence of 'a
  type 'a lookup

  (** Pin the standby login, independently observed role OID, tenant and layout. *)
  val bind : pool:pool -> login:string -> login_oid:int64 -> tenant_id:int64 ->
    Schema.Tenant_v1.t -> (reader, Error.t) result

  (** Trusted connector bridge. The source must authenticate a v5 guard for
      the named login and database and enforce its generation policy. Tenant
      lookups still verify the guard's internal identity on the leased
      PostgreSQL backend. *)
  val bind_admitted : source:Read_router.source -> database:string -> system_identifier:string ->
    login:string -> login_oid:int64 -> tenant_id:int64 -> Schema.Tenant_v1.t -> (reader, Error.t) result

  (** Pair the reader with a separate writer binding for the exact same tenant and
      layout. The approved wrapper owns its fence scope. *)
  val approve : writer:Tenant.binding -> reader:reader -> system_identifier:string -> timeline:int64 ->
    (t, Error.t) result

  (** Construct a bounded lookup with equality on the declared tenant and ID
      columns. The capability supplies the tenant; the caller supplies only the ID. *)
  val lookup : Schema.Tenant_v1.t -> id:int64 Query.column -> tenant:int64 Query.column ->
    'a Query.row -> ('a lookup, Error.t) result

  val run_fenced : t -> (Unit_of_work.t -> ('a, Error.t) result) ->
    ('a confirmed, Error.t) result

  (** Check replay and pin the protected relation before looking up the row.
      The statement checks the active binding and reads in a single snapshot.
      This operation uses only the approved standby and does not wait for replay. *)
  val find_opt_after : t -> fence -> 'a lookup -> int64 ->
    ('a option, Read_router.fence_error) result
end

val unit_of_work : pool -> Unit_of_work.manager
val in_work : pool:pool -> Unit_of_work.t -> (runtime session -> ('a, Error.t) result) -> ('a, Error.t) result
module Work : sig
  type access

  (** Capture a one-way rollback request for this unit. It can be invoked
      from any domain until work closes. The closure holds only the atomic
      guard state, and repeated or late requests are inert. *)
  val rollback_veto : Unit_of_work.t -> (unit -> unit)

  (** Guard a reviewed operation on the original fiber of a live unit. The
      callback can make sequential joins. Rejection, a returned error or an
      exception makes this unit rollback-only even if its caller recovers. *)
  val guard : pool:pool -> Unit_of_work.t -> (unit -> ('a, Error.t) result) -> ('a, Error.t) result

  (** Join the binding's exact pool and verify its locked tenant authority on
      the current work session. An error or exception vetoes the outer commit.
      The access expires when the callback returns. *)
  val with_tenant : Tenant.binding -> Unit_of_work.t ->
    (Tenant.access -> ('a, Error.t) result) -> ('a, Error.t) result
  val with_access : pool:pool -> Unit_of_work.t -> (access -> ('a, Error.t) result) -> ('a, Error.t) result
  val find : access -> ('p, 'r, [`One]) Query.t -> 'p -> ('r, Error.t) result
  val find_opt : access -> ('p, 'r, [`Zero | `One]) Query.t -> 'p -> ('r option, Error.t) result
  val collect : access -> ('p, 'r, [`Zero | `One | `Many]) Query.t -> 'p -> ('r list, Error.t) result
  val page : ?after:('p, 'k) Query.Keyset.cursor -> access -> ('p, 'k, 'r) Query.Keyset.t ->
    'p -> (('r, ('p, 'k) Query.Keyset.cursor) Query.Keyset.page, Error.t) result
  val navigate : ?cursor:('p, 'k) Query.Keyset.navigation -> access -> ('p, 'k, 'r) Query.Keyset.t ->
    'p -> (('r, ('p, 'k) Query.Keyset.navigation) Query.Keyset.window, Error.t) result
  val paginate : access -> ('p, 'r) Query.Pagination.t -> 'p -> Query.Pagination.request ->
    ('r Query.Pagination.counted, Error.t) result
  val simple_paginate : access -> ('p, 'r) Query.Pagination.t -> 'p -> Query.Pagination.request ->
    ('r Query.Pagination.simple, Error.t) result
  val insert_batch : access -> 'p Query.batch_insert -> 'p list -> (int, Error.t) result
  val upsert_batch : access -> 'p Query.batch_upsert -> 'p list -> (int, Error.t) result
  val update_batch : access -> ('k,'p) Query.batch_update -> 'k list -> 'p -> (int, Error.t) result
  val delete_batch : access -> 'k Query.batch_delete -> 'k list -> (int, Error.t) result
  val exec : access -> ('p, unit, [`Zero]) Query.t -> 'p -> (int, Error.t) result

  (** Compare a bounded lowercase login against the session identity observed
      on checkout. The checked value is available only through live work. *)
  val login_is : access -> string -> (bool, Error.t) result

  (** The row remains locked until the surrounding transaction ends. [None]
      does not lock the missing key. *)
  val lock : access -> ('k, 'r) Query.locked_read -> 'k -> ('r option, Error.t) result

  (** Lock the first matching unlocked row until the surrounding transaction ends. *)
  val take_first : access -> ('p, 'r) Query.skip_locked_one -> 'p -> ('r option, Error.t) result

  (** Sample database wall time in a separate statement after all required locks. *)
  val wall_now : access -> (Db_time.t, Error.t) result
end

(** Reviewed portable cursor service adapter. The caller authenticates the
    position and associated context. Tenant reads derive the role OID and
    check the table in the same transaction as the page query. A tenant source
    can execute only within its callback and originating fiber. *)
module Portable_adapter : sig
  type 'r source
  type seek = After of string | Before of string
  val max_position_bytes : int
  val public : pool -> ('p,'k,'r) Query.Keyset.t -> 'p ->
    ('r source -> ('a, Error.t) result) -> ('a, Error.t) result
  val tenant : Tenant.binding -> (int64 * 'p,'k,'r) Query.Keyset.t -> 'p ->
    ('r source -> ('a, Error.t) result) -> ('a, Error.t) result
  val context : 'r source -> string list
  val backward_statement : 'r source -> string
  val navigate : 'r source -> seek option -> ('r list * string option * string option,Error.t) result
  val read : 'r source -> string option -> ('r list * string option, Error.t) result
end

module Adapter : sig
  (** Trusted migration engine only; no application SQL strings are accepted. *)
  val exec : migration session -> ('p, unit, [`Zero]) Caqti.Template.Request.t -> 'p -> (unit, Error.t) result
  val find : migration session -> ('p, 'r, [`One]) Caqti.Template.Request.t -> 'p -> ('r, Error.t) result
  val collect : migration session -> ('p, 'r, [`Zero | `One | `Many]) Caqti.Template.Request.t -> 'p -> ('r list, Error.t) result
end

(** Explicit primary read capability for publicly readable models. Each scope uses
    one read-only Repeatable Read transaction. A batch loads up to 32 distinct
    keys in input order, using one parameterized SELECT. Empty batches spend no
    query. Each scope admits 1..32 SELECTs and returns [Busy] on exhaustion. *)
module Relations : sig
  type binding
  type access
  val bind : pool:pool -> Relation.packed list -> (binding,Error.t) result
  val read : max_queries:int -> binding -> (access -> ('a,Error.t) result) -> ('a,Error.t) result
  val select_parents : access -> ('params,'p,'r) Relation.parent_filter -> 'params ->
    (('p,'r) Relation.item list,Error.t) result
  val eager : access -> ('p,'v) Relation.t -> 'p Relation.key list -> (('p Relation.key * 'v) list,Error.t) result
  val load : access -> ('p,'v) Relation.t -> 'p Relation.key -> ('v,Error.t) result
  val polymorphic : access -> ('s,'v) Relation.polymorphic -> 's Relation.key list ->
    (('s Relation.key * 'v option) list,Error.t) result
  val queries_used : access -> (int,Error.t) result
end

(** A fixed compare-and-set operation on publicly scoped repository models. *)
module Model_changes : sig
  type ('s,'t,'v) binding
  val bind : pool:pool -> ('s,'t,'v) Relation.Change.t -> (('s,'t,'v) binding,Error.t) result
  val apply : ('s,'t,'v) binding -> source:'s Relation.key -> targets:'t Relation.key list ->
    expected:'v -> replacement:'v -> (Relation.Change.outcome,Error.t) result
end

(** A reviewed versioned repository on a public primary pool. A change and
    both hooks share one unit of work. Any refusal vetoes that unit. *)
module Versioned : sig
  type ('m,'v) binding
  val bind : pool:pool -> ?hooks:(Unit_of_work.t,'m,'v) Versioned_model.hooks ->
    ('m,'v) Versioned_model.t -> (('m,'v) binding,Error.t) result
  val find : ?work:Unit_of_work.t -> ?scope:'m Versioned_model.read_scope -> ('m,'v) binding -> 'm Relation.key ->
    (('m,'v) Versioned_model.snapshot option,Error.t) result
  val find_with_visibility : ?work:Unit_of_work.t -> ?scope:'m Versioned_model.read_scope -> visibility:Versioned_model.visibility -> ('m,'v) binding ->
    'm Relation.key -> (('m,'v) Versioned_model.snapshot option,Error.t) result
  val find_projected : ?work:Unit_of_work.t -> ?scope:'m Versioned_model.read_scope -> ('m,'v) binding ->
    ('m,'r) Versioned_model.projection -> 'm Relation.key -> ('r option,Error.t) result
  val restore : ?work:Unit_of_work.t -> ('m,'v) binding -> ('m,'v) Versioned_model.snapshot ->
    (('m,'v) Versioned_model.snapshot,Error.t) result
  val force_delete : ?work:Unit_of_work.t -> ('m,'v) binding -> ('m,'v) Versioned_model.snapshot ->
    (unit,Error.t) result
  val mutate : ?work:Unit_of_work.t -> ('m,'v) binding -> ('m,'v) Versioned_model.change ->
    (('m,'v) Versioned_model.event,Error.t) result
end

(** Trusted account bridge. Acquiring a binding requires both deployment
    credentials. The account service owns the verified actor and work unit. *)
module Shared_tenant : sig
  type binding
  type read
  type change
  type 'mode access
  val same_database : pool -> pool -> bool
  val bind : data:pool -> issuer:pool -> Schema.Tenant_v1.t -> (binding, Error.t) result
  type relations

  (** Shared scopes pin all registered business layouts in qualified table-name
      order and recheck their catalog and membership evidence before use. *)
  val bind_relations : data:pool -> issuer:pool -> Relation.packed list -> (relations,Error.t) result
  type ('s,'t,'v) change_set
  val bind_change : data:pool -> issuer:pool -> ('s,'t,'v) Relation.Change.t -> (('s,'t,'v) change_set,Error.t) result
  val with_change_set : ('s,'t,'v) change_set -> Unit_of_work.t -> verified_actor:int64 -> tenant:int64 ->
    source:'s Relation.key -> targets:'t Relation.key list -> expected:'v -> replacement:'v -> (Relation.Change.outcome,Error.t) result
  val with_relations : max_queries:int -> relations -> Unit_of_work.t -> verified_actor:int64 -> tenant:int64 ->
    (Relations.access -> ('a,Error.t) result) -> ('a,Error.t) result
  type ('m,'v) versioned
  val bind_versioned : data:pool -> issuer:pool -> ?hooks:(change access,'m,'v) Versioned_model.hooks ->
    ('m,'v) Versioned_model.t -> (('m,'v) versioned,Error.t) result
  val versioned_find : ?scope:'m Versioned_model.read_scope -> ('m,'v) versioned -> Unit_of_work.t -> verified_actor:int64 -> tenant:int64 ->
    'm Relation.key -> (('m,'v) Versioned_model.snapshot option,Error.t) result
  val versioned_find_with_visibility : ?scope:'m Versioned_model.read_scope -> visibility:Versioned_model.visibility -> ('m,'v) versioned ->
    Unit_of_work.t -> verified_actor:int64 -> tenant:int64 -> 'm Relation.key ->
    (('m,'v) Versioned_model.snapshot option,Error.t) result
  val versioned_find_projected : ?scope:'m Versioned_model.read_scope -> ('m,'v) versioned ->
    Unit_of_work.t -> verified_actor:int64 -> tenant:int64 -> ('m,'r) Versioned_model.projection ->
    'm Relation.key -> ('r option,Error.t) result
  val versioned_restore : ('m,'v) versioned -> Unit_of_work.t -> verified_actor:int64 -> tenant:int64 ->
    ('m,'v) Versioned_model.snapshot -> (('m,'v) Versioned_model.snapshot,Error.t) result
  val versioned_force_delete : ('m,'v) versioned -> Unit_of_work.t -> verified_actor:int64 -> tenant:int64 ->
    ('m,'v) Versioned_model.snapshot -> (unit,Error.t) result
  val versioned_change : ('m,'v) versioned -> Unit_of_work.t -> verified_actor:int64 -> tenant:int64 ->
    ('m,'v) Versioned_model.change -> (('m,'v) Versioned_model.event,Error.t) result
  val with_read : binding -> Unit_of_work.t -> verified_actor:int64 -> tenant:int64 ->
    (read access -> ('a,Error.t) result) -> ('a,Error.t) result

  (** Opaque tenant quota identity from verified membership. It remains
      valid only in the originating fiber and live read callback. *)
  type quota_identity
  val quota_identity : read access -> quota_identity
  val with_quota_key : quota_identity -> (string -> ('a,Error.t) result) -> ('a,Error.t) result

  val with_change : binding -> Unit_of_work.t -> verified_actor:int64 -> tenant:int64 ->
    (change access -> ('a,Error.t) result) -> ('a,Error.t) result

  (** Trusted account bridge supplies the current account generation and
      credential revision. The source uses the verified actor, tenant and
      database role evidence and expires with the read access. *)
  val cursor : read access -> policy:string -> account_generation:int64 -> credential_revision:int64 ->
    (int64 * 'p, 'k, 'r) Query.Keyset.t -> 'p ->
    ('r Portable_adapter.source -> ('a, Error.t) result) -> ('a, Error.t) result

  val find : 'mode access -> (int64 * 'p, 'r, [`One]) Query.Read.t -> 'p -> ('r, Error.t) result
  val find_opt : 'mode access -> (int64 * 'p, 'r, [`Zero | `One]) Query.Read.t -> 'p -> ('r option, Error.t) result
  val nearest_vector : read access -> Vector.approval -> Vector.search -> Vector.value -> (Vector.hit list,Error.t) result
  val collect : 'mode access -> (int64 * 'p, 'r, [`Zero | `One | `Many]) Query.Read.t -> 'p -> ('r list, Error.t) result
  val insert : change access -> (int64 * 'p, 'r, [`One]) Query.t -> 'p -> ('r, Error.t) result
  val insert_batch : change access -> (int64 * 'p) Query.batch_insert -> 'p list -> (int, Error.t) result
  val upsert_batch : change access -> (int64 * 'p) Query.batch_upsert -> 'p list -> (int, Error.t) result
  val update_batch : change access -> (int64,'p) Query.batch_update -> int64 list -> 'p -> (int, Error.t) result
  val delete_batch : change access -> int64 Query.batch_delete -> int64 list -> (int, Error.t) result
  val exec : change access -> (int64 * 'p, unit, [`Zero]) Query.t -> 'p -> (int, Error.t) result
end
