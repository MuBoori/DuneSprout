(** Reviewed worker composition and dispatcher operations. *)
type t
type lease

(** Repair_required identifies a selected row whose locked body or identity
    cannot be validated. The claim leaves its data untouched. *)
type poll = Empty | Terminalized | Repair_required | Acquired of lease
type ownership = Current | Lost
type execution = Handled of Queue_bootstrap.handler_result | Ownership_lost

(** Prepare immutable domain evidence under the job lock, returning the scoped
    effect action. The worker resamples its fence before invoking the action. *)
type adapter = Framework_db.Postgres.Work.access -> job_id:int64 -> operation_id:string ->
  encoded_payload:string -> ((unit -> (unit, Framework_db.Error.t) result), Framework_db.Error.t) result
type registration = Register : 'a Queue_declaration.job * adapter -> registration

(** Provision a fixed mutex row for an exclusive job as part of an application
    migration. Deployments without exclusive job declarations use no mutex
    tables or grants. The ordinary worker's queue lease owns the mutex. *)
module Execution_mutex : sig
  val schema : Framework_db.Schema.action list
  val provision : 'a Queue_declaration.job ->
    (Framework_db.Schema.action, Queue_declaration.registry_error) result
end

val create : pool:Framework_db.Postgres.pool -> Queue_bootstrap.registry -> registration list ->
  (t, Queue_bootstrap.registry_error) result

(** Load the stored trace at claim time. Historical untraced jobs remain
    eligible. Retries use the original job correlation. *)
val create_traced : pool:Framework_db.Postgres.pool -> Queue_bootstrap.registry -> registration list ->
  (t, Queue_bootstrap.registry_error) result

(** Inject a reviewed sink for job-attempt lifecycle and handler logs.
    [read_traces] uses the optional trace storage on claim. *)
val create_logged : sink:Framework_core.Scoped_log.Adapter.sink -> read_traces:bool ->
  pool:Framework_db.Postgres.pool -> Queue_bootstrap.registry -> registration list ->
  (t, Queue_bootstrap.registry_error) result

(** Optional PostgreSQL lease budgets spanning independently running workers. *)
module Budget : sig
  type group
  type t

  (** A stable slot 1..32, 1..32 leases and 1..8 distinct declarations. *)
  val group : slot:int -> name:string -> max_leases:int -> Queue_bootstrap.declaration list ->
    (group, Queue_bootstrap.registry_error) result

  (** Up to 32 distinct groups and 64 distinct job identities in total. *)
  val catalog : group list -> (t, Queue_bootstrap.registry_error) result

  (** Install the immutable catalog pins in a fresh reviewed migration. *)
  val schema : t -> Framework_db.Schema.action list

  (** Offline v1 catalog projection for ordinary jobs. Routed jobs select v2
      and bind the stored cohort into the catalog pin. Routed chains use v3 and routed batches use v4. *)
  val inspect : t -> Yojson.Basic.t
end

(** The registry must supply every catalog declaration. The pool must use the
    dedicated [framework_budget_worker] login and its reviewed grant cutover. *)
val create_budgeted : budgets:Budget.t -> ?sink:Framework_core.Scoped_log.Adapter.sink ->
  ?read_traces:bool -> pool:Framework_db.Postgres.pool -> Queue_bootstrap.registry -> registration list ->
  (t, Queue_bootstrap.registry_error) result

type preferences
val preferences : Queue_declaration.Queue.t list -> (preferences, Queue_bootstrap.registry_error) result

(** Ordered queues, each eligible for at least one registered job. Ordinary
    jobs participate only in the default queue. *)
val create_routed : preferences:preferences -> ?budgets:Budget.t ->
  ?sink:Framework_core.Scoped_log.Adapter.sink -> ?read_traces:bool ->
  pool:Framework_db.Postgres.pool -> Queue_bootstrap.registry -> registration list ->
  (t, Queue_bootstrap.registry_error) result

(** Offline projection of the supplied registry and worker preference declaration. *)
val inspect_routes : Queue_bootstrap.registry -> preferences ->
  (Yojson.Basic.t, Queue_bootstrap.registry_error) result
val queue_preferences : t -> Queue_declaration.Queue.t list option
val registered_jobs_in : t -> Queue_declaration.Queue.t -> (string * int) list
val claim_one_in : t -> queue:Queue_declaration.Queue.t -> name:string -> version:int ->
  (poll, Framework_db.Error.t) result

val registered_jobs : t -> (string * int) list

(** A routed worker may use the implicit default only when its preferences
    admit that queue. *)
val claim_one : t -> name:string -> version:int -> (poll, Framework_db.Error.t) result
val renew : lease -> (ownership, Framework_db.Error.t) result
val release : lease -> (ownership, Framework_db.Error.t) result

(** Successful settlement requires a confirmed receipt from this reservation. *)
val settle : lease -> [ `Succeeded | `Rejected ] -> (ownership, Framework_db.Error.t) result

(** Run the claimed attempt outside a transaction. Opt-in providers can refuse
    handler entry and release before settlement. The worker skips a handler if
    its lease was abandoned during provider acquisition. Receipt operations
    check ownership in their own short transactions. A failed or ambiguous
    effect closes the handle and takes precedence over a returned disposition
    or an ordinary provider cleanup failure. *)
val perform : lease -> (execution, Framework_db.Error.t) result

(** Close local authority. An already running transaction can still complete. *)
val abandon : lease -> unit

(** True after ambiguous COMMIT or cancellation during an owned transaction. *)
val outcome_uncertain : lease -> bool
