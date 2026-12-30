type error = Database of Framework_db.Error.t | Drift of string | Unknown of string
  | History_order | Irreversible of string | Unsafe_ledger | Invalid_steps | Rollback_target_changed | Apply_target_changed
  | Snapshot_mismatch | Snapshot_target_not_empty | Store_exists | Store_pins | Store_missing | Store_current
  | Store_unsupported
val code : error -> string
val message : error -> string
type state = Pending | Applied of int
type status = { version : string; name : string; checksum : string; state : state }
type direction = Up | Down
type step = { version : string; name : string; checksum : string; direction : direction; sql : string list }

(** [Rollback_version m] selects exactly one migration. Preview and execution each
    check its version and checksum against the latest applied entry under the migration lock. *)
type operation = Apply | Apply_version of Migration.t | Rollback of int option | Rollback_version of Migration.t
type selection_error = Step_count | Version_step_count | Version_required | Unknown_version | Checksum_mismatch

(** Select all pending migrations, or verify a pin offline and select exactly
    the next pending migration. Both preview and execution recheck the live
    ledger under the migration lock. *)
val select_apply : ?version:string -> ?checksum:string ->
  Migration.manifest -> (operation, Migration.verification_error) result

(** Select a rollback from the compiled manifest without opening a connection.
    A checksum pins the supplied version. Execution still checks live history under lock. *)
val select_rollback : ?steps:int -> ?version:string -> ?checksum:string ->
  Migration.manifest -> (operation, selection_error) result
val selection_diagnostic : selection_error -> string * string

val status : stdenv:Caqti_eio.stdenv -> Framework_db.Postgres.migration Framework_db.Postgres.Config.t ->
  Migration.manifest -> (status list, error) result
val pretend : stdenv:Caqti_eio.stdenv -> Framework_db.Postgres.migration Framework_db.Postgres.Config.t ->
  Migration.manifest -> operation -> (step list, error) result

(** Execute the selected operation. For an unpinned apply, [individual:true]
    records each migration in a separate batch. A pinned apply always selects
    at most one migration. *)
val execute_with_batches : individual:bool -> stdenv:Caqti_eio.stdenv ->
  Framework_db.Postgres.migration Framework_db.Postgres.Config.t ->
  Migration.manifest -> operation -> (step list, error) result
val execute : stdenv:Caqti_eio.stdenv -> Framework_db.Postgres.migration Framework_db.Postgres.Config.t ->
  Migration.manifest -> operation -> (step list, error) result
val up : stdenv:Caqti_eio.stdenv -> Framework_db.Postgres.migration Framework_db.Postgres.Config.t ->
  Migration.manifest -> (step list, error) result

(** Apply pending migrations under one migration lock. Each committed migration
    receives the next batch number, so a default rollback selects only the latest one. *)
val up_stepwise : stdenv:Caqti_eio.stdenv -> Framework_db.Postgres.migration Framework_db.Postgres.Config.t ->
  Migration.manifest -> (step list, error) result
val rollback : ?steps:int -> stdenv:Caqti_eio.stdenv -> Framework_db.Postgres.migration Framework_db.Postgres.Config.t ->
  Migration.manifest -> (step list, error) result


(** Verify the pinned prefix against the compiled manifest and check the fresh
    application target under the migration lock. Preview makes no schema changes. *)
val preview_bootstrap : stdenv:Caqti_eio.stdenv -> Framework_db.Postgres.migration Framework_db.Postgres.Config.t ->
  Migration.manifest -> Snapshot.t -> (unit, error) result

(** Apply the reviewed typed actions and record the pinned prefix as batch 1 in
    a single transaction. Requires exclusive provisioning of the target. *)
val bootstrap : stdenv:Caqti_eio.stdenv -> Framework_db.Postgres.migration Framework_db.Postgres.Config.t ->
  Migration.manifest -> Snapshot.t -> (unit, error) result

(** The operator audit store, installed once from its own manifest and
    recorded in its own ledger [framework_internal.framework_audit_migrations],
    so that it does not depend on the application migration order. Reviewed
    installation composition only ([audit:install]). *)
module Audit_store : sig
  (** The version and checksum of every migration in [manifest], in order. *)
  val pins : Migration.manifest -> (string * string) list

  (** [Store_pins] without a connection unless the compiled manifest equals
      [pins]. Under the migration lock and in one transaction: [Store_exists]
      when the audit-store ledger exists or [absent] reports an existing store;
      otherwise create the ledger, apply every migration's [up] actions in
      order, record each by version and checksum as batch 1 and run [finish]
      on the same transaction before it commits. Any failure rolls the whole
      installation back. [Database Commit_unknown] is never retried. *)
  val install : stdenv:Caqti_eio.stdenv -> Framework_db.Postgres.migration Framework_db.Postgres.Config.t ->
    Migration.manifest -> pins:(string * string) list ->
    absent:(Framework_db.Postgres.migration Framework_db.Postgres.session -> (bool, Framework_db.Error.t) result) ->
    finish:(Framework_db.Postgres.migration Framework_db.Postgres.session -> (unit, Framework_db.Error.t) result) ->
    (step list, error) result

  (** [Store_pins] without a connection unless the compiled manifest equals
      [pins]. Under the migration lock: [Store_missing] without an audit-store
      ledger or history; the recorded history must be a prefix of the
      manifest (otherwise [Drift], [Unknown] or [History_order]);
      [Store_current] when nothing is pending; [Store_unsupported] unless
      the names of the unrecorded migrations are exactly [pending], in
      order. Otherwise, in one transaction, apply only those migrations,
      record them as one new batch and run [finish] before it commits. Any
      failure rolls the whole upgrade back. [Database Commit_unknown] is
      never retried. *)
  val upgrade : stdenv:Caqti_eio.stdenv -> Framework_db.Postgres.migration Framework_db.Postgres.Config.t ->
    Migration.manifest -> pins:(string * string) list -> pending:string list ->
    finish:(Framework_db.Postgres.migration Framework_db.Postgres.session -> (unit, Framework_db.Error.t) result) ->
    (step list, error) result

  (** [Store_pins] without a connection unless the compiled manifest equals
      [pins]. Under the migration lock: [Store_missing] without an audit-store
      ledger or history; the recorded history must be a prefix of the
      manifest (otherwise [Drift], [Unknown] or [History_order]) and
      [Store_unsupported] unless every pinned migration is recorded. Then
      only [finish] runs, on one transaction that commits when it succeeds;
      nothing is applied or recorded. [Database Commit_unknown] is never
      retried. *)
  val repair : stdenv:Caqti_eio.stdenv -> Framework_db.Postgres.migration Framework_db.Postgres.Config.t ->
    Migration.manifest -> pins:(string * string) list ->
    finish:(Framework_db.Postgres.migration Framework_db.Postgres.session -> (unit, Framework_db.Error.t) result) ->
    (unit, error) result

  (** The audit-store ledger against its compiled manifest, as [status]. *)
  val status : stdenv:Caqti_eio.stdenv -> Framework_db.Postgres.migration Framework_db.Postgres.Config.t ->
    Migration.manifest -> (status list, error) result
end

(** Opt-in, nontransactional B-tree index builds. Plans use the migration login
    and advisory lock, with a separate bounded intent journal. *)
module Online : sig
  type plan
  type error
  type state = Ready | Occupied | Invalid | Observed | Unresolved | Applied | Changed
  type report = {state:state; oid:int64 option; attempt:string option}

  val plan : Framework_db.Schema.Index.t -> plan
  val name : plan -> string
  val sql : plan -> string
  val checksum : plan -> string
  val state_name : state -> string
  val error_code : error -> string
  val error_message : error -> string

  val status : stdenv:Caqti_eio.stdenv -> Framework_db.Postgres.migration Framework_db.Postgres.Config.t ->
    plan -> (report, error) result
  val apply : stdenv:Caqti_eio.stdenv -> Framework_db.Postgres.migration Framework_db.Postgres.Config.t ->
    plan -> (report, error) result

  (** Offline construction of one reviewed catalog observation. Live recovery
      checks the journal and catalog again before changing the receipt. *)
  type attempt
  type recovery
  val attempt : string -> (attempt, error) result
  val confirm_absence : attempt -> recovery
  val confirm_oid : attempt -> int64 -> (recovery, error) result
  val recover : stdenv:Caqti_eio.stdenv -> Framework_db.Postgres.migration Framework_db.Postgres.Config.t ->
    plan -> recovery -> (report, error) result

  (** After independent review, confirm the exact live OID for an unresolved intent. *)
  val adopt : stdenv:Caqti_eio.stdenv -> Framework_db.Postgres.migration Framework_db.Postgres.Config.t ->
    plan -> attempt:string -> oid:int64 -> (report, error) result

  (** Clear precisely the reviewed intent while its named index is absent.
      This makes a new apply possible and does not itself start another build. *)
  val clear_absent : stdenv:Caqti_eio.stdenv -> Framework_db.Postgres.migration Framework_db.Postgres.Config.t ->
    plan -> attempt:string -> (report, error) result
end
