(** Reviewed composition only. Standalone submission and status own their outer transaction. *)
type 'a t
type evidence = {
  job_id : int64;
  encoded_mode : string;
  requested_delay_ms : int64;
  pruned_job_id : int64 option;
  receipt_present : bool;
}
type adapter = {
  lookup : Framework_db.Postgres.Work.access -> operation_id:string ->
    (evidence option, Framework_db.Error.t) result;
  record : Framework_db.Postgres.Work.access -> operation_id:string -> job_id:int64 ->
    encoded_mode:string -> delay_ms:int64 -> (unit, Framework_db.Error.t) result;
}
type routed_evidence = {
  evidence : evidence;
  job_name : string;
  job_version : int;
  destination : Queue_declaration.Queue.t;
}

type routed_adapter = {
  lookup_routed : Framework_db.Postgres.Work.access -> operation_id:string ->
    (routed_evidence option, Framework_db.Error.t) result;
  record_routed : Framework_db.Postgres.Work.access -> operation_id:string -> job_id:int64 ->
    encoded_mode:string -> delay_ms:int64 -> job_name:string -> job_version:int ->
    destination:Queue_declaration.Queue.t -> (unit, Framework_db.Error.t) result;
}

val routing_schema : Framework_db.Schema.action list

(** Bind default delivery or an admitted override to the exact declared job.
    Retain the logical job identity and route in application intent evidence through pruning. *)
val bind_routed : ?destination:Queue_declaration.Queue.t -> pool:Framework_db.Postgres.pool ->
  Queue_bootstrap.registry -> 'a Queue_declaration.job -> routed_adapter ->
  ('a t, Queue_bootstrap.registry_error) result

type outcome =
  | Committed of {phase : Queue_lifecycle.phase; receipt_present : bool}
  | Committed_pruned of {receipt_present : bool}
  | Not_observed | Conflict | Indeterminate | Invalid | Full | Commit_unknown | Unavailable

type submission = Active_duplicate | Submission of outcome

val bind : pool:Framework_db.Postgres.pool -> Queue_bootstrap.registry ->
  'a Queue_declaration.job -> adapter -> ('a t, Queue_bootstrap.registry_error) result

(** Narrow the bound producer to a standalone submit-only application capability. *)
val submitter : 'a t -> 'a Queue_submission.submitter

val valid_request : operation_id:string -> delay_ms:int64 -> bool
val submit : 'a t -> operation_id:string -> 'a -> delay_ms:int64 -> outcome


(** Attach the correlation identifier to a new job in the same transaction.
    Duplicate submissions retain the original job's correlation. *)
val submit_traced : trace:Framework_core.Trace_id.t -> 'a t ->
  operation_id:string -> 'a -> delay_ms:int64 -> outcome

(** Distinguish a fresh operation suppressed by an already-active scope
    from the recorded outcome of an operation ID. [submit] and [submit_traced]
    preserve their existing type and report such suppression as [Conflict]. *)
val submit_with_uniqueness : 'a t -> operation_id:string -> 'a -> delay_ms:int64 -> submission
val submit_traced_with_uniqueness : trace:Framework_core.Trace_id.t -> 'a t ->
  operation_id:string -> 'a -> delay_ms:int64 -> submission

val status : 'a t -> operation_id:string -> 'a -> delay_ms:int64 -> outcome

type admission
type operation_id
type delay
type job_id

(** Validate a 32-character lowercase hexadecimal operation identifier and a
    delay of 0 through 2,678,400,000 milliseconds. *)
val operation_id : string -> (operation_id, Framework_db.Error.t) result
val delay : int64 -> (delay, Framework_db.Error.t) result

(** For linking application rows in the same transaction. This provisional ID
    is not evidence of a committed job. *)
val job_id_to_int64 : job_id -> int64

(** Lock admission in existing work on its original fiber. A successful
    callback must perform exactly one fresh enqueue under this admission.
    Call enqueue before taking additional domain locks. Errors and exceptions
    make the surrounding work rollback-only, even when caught. *)
val with_admission : 'a t -> work:Framework_db.Postgres.Unit_of_work.t ->
  (admission -> ('b, Framework_db.Error.t) result) -> ('b, Framework_db.Error.t) result

(** Insert a fresh intent, update capacity and record the bound adapter's domain
    evidence. A rejected call vetoes both the supplied work and the admission's
    originating work while either is still live, including after the admission
    callback has returned. Existing intent returns Conflict, including identical intent, so
    ancillary mutations roll back. Only outer success confirms the entire unit.
    Reconcile Commit_unknown with status on a fresh unit before any new action. *)
val enqueue : 'a t -> admission -> work:Framework_db.Postgres.Unit_of_work.t ->
  operation_id -> delay:delay -> 'a -> (job_id, Framework_db.Error.t) result

(** The traced form of [enqueue]. The trace commits with the surrounding work. *)
val enqueue_traced : trace:Framework_core.Trace_id.t -> 'a t -> admission ->
  work:Framework_db.Postgres.Unit_of_work.t -> operation_id -> delay:delay -> 'a ->
  (job_id, Framework_db.Error.t) result

(** Reenqueue a retained, exhausted, receipt-free intent using its exact
    source identity and the approved payload from its operation adapter.
    The fresh replacement acquires ordinary queue admission and, for a
    unique job, reacquires its declared scope. Review and record any operator
    lineage in the same work. A refusal vetoes the whole work. Use the
    replacement operation ID for fresh status after an uncertain COMMIT. *)
val retry_exhausted : 'a t -> admission -> work:Framework_db.Postgres.Unit_of_work.t ->
  source_job_id:int64 -> source_operation:operation_id -> replacement:operation_id ->
  (job_id, Framework_db.Error.t) result

module Batch : sig
  type delivery = Delivery : 'a Queue_declaration.job * 'a -> delivery
  type plan
  val plan : Queue_bootstrap.registry -> delivery list -> (plan, Framework_db.Error.t) result

  type present = {
    slot : int; key : Queue_declaration.delivery_key; job_id : int64;
    name : string; version : int64; payload : string; lifecycle : Queue_lifecycle.t;
  }
  type inserted = {slot : int; key : Queue_declaration.delivery_key; job_id : int64}
  type 'a decision =
    | Observe of 'a
    | Append of plan * (inserted list -> ('a, Framework_db.Error.t) result)
  type error = Full | Database of Framework_db.Error.t

  (** Acquire queue admission, call [prepare] to lock the occurrence gate,
      then probe all eight possible keys in increasing slot order. [decide]
      receives those present, including historical versions. [Append] requires
      no existing jobs, 1..8 distinct registered slots and enough free places
      among the 4096 physical queue rows. All jobs share one database timestamp.
      The callback receives provisional IDs in increasing slot order and writes
      domain evidence in the same outer unit. An error vetoes that unit even if
      caught. Queue submissions and other admissions inside a batch veto its
      work. Only the outer commit confirms success. Reconcile an unknown
      commit using a fresh observation. *)
  val run : pool:Framework_db.Postgres.pool -> work:Framework_db.Postgres.Unit_of_work.t ->
    registry:Queue_bootstrap.registry -> occurrence:Queue_declaration.occurrence_id ->
    prepare:(unit -> ('p, Framework_db.Error.t) result) ->
    decide:('p -> present list -> ('a decision, Framework_db.Error.t) result) ->
    ('a, error) result

  (** Attach the same immutable correlation identifier to each fresh delivery.
      The trace rows commit with all jobs and domain evidence. Observation and
      replay preserve the original trace, including historical jobs without
      one. The registered plan authorizes the deliveries. *)
  val run_traced : trace:Framework_core.Trace_id.t -> pool:Framework_db.Postgres.pool ->
    work:Framework_db.Postgres.Unit_of_work.t ->
    registry:Queue_bootstrap.registry -> occurrence:Queue_declaration.occurrence_id ->
    prepare:(unit -> ('p, Framework_db.Error.t) result) ->
    decide:('p -> present list -> ('a decision, Framework_db.Error.t) result) ->
    ('a, error) result
end

(** Opt-in ordered standalone chains. A step-only adapter owns the eight
    reserved step keys. A callback plan also requires lookup of both reserved
    callback keys, including retained prune markers. *)
module Chain : sig
  type step = Queue_chain_submission.step = Step : 'a Queue_declaration.job * 'a -> step
  type plan
  type routed_plan
  type phase = Dormant | Waiting | Leased | Succeeded |
    Failed of Queue_lifecycle.terminal | Stopped | Pruned of {receipt_present:bool}
  type outcome =
    | Observed of phase list | Not_observed | Retired | Conflict | Full
    | Commit_unknown | Indeterminate | Unavailable

  (** Compile 2–8 ordered steps from the exact linked chain declarations. *)
  val plan : Queue_bootstrap.registry -> step list -> (plan, Framework_db.Error.t) result

  (** Reserve optional typed callback jobs alongside the ordered steps. *)
  val plan_with_callbacks : Queue_bootstrap.registry -> ?on_success:step -> ?on_failure:step ->
    step list -> (plan, Framework_db.Error.t) result

  (** Bounded offline named plans matched to the exact linked job registry.
      A found plan is the same typed plan submitted by the reviewed producer. *)
  module Catalog : sig
    type registration
    type t
    type description = {
      name:string;
      version:int;
      steps:(string * int) list;
      on_success:(string * int) option;
      on_failure:(string * int) option;
    }

    type routed_description = {
      routed_name:string;
      routed_version:int;
      default:Queue_declaration.Queue.t option;
      routed_steps:(string * int * Queue_declaration.Queue.t) list;
      success:(string * int * Queue_declaration.Queue.t) option;
      failure:(string * int * Queue_declaration.Queue.t) option;
    }

    val register : name:string -> version:int -> plan -> (registration, Framework_db.Error.t) result
    val register_routed : name:string -> version:int -> routed_plan ->
      (registration, Framework_db.Error.t) result
    val create : Queue_bootstrap.registry -> registration list -> (t, Framework_db.Error.t) result
    val belongs_to : Queue_bootstrap.registry -> t -> bool
    val find : t -> name:string -> version:int -> plan option
    val find_routed : t -> name:string -> version:int -> routed_plan option
    val descriptions : t -> description list
    val routed_descriptions : t -> routed_description list
  end

  (** Registry-bound submission authority for ordinary application code. *)
  val submitter : pool:Framework_db.Postgres.pool -> adapter:adapter -> Queue_bootstrap.registry ->
    Queue_chain_submission.submitter

  (** Charge all steps and configured callbacks atomically. Only the first step is initially eligible.
      Reconcile an unknown commit via fresh status using the exact plan and ID. *)
  val submit : pool:Framework_db.Postgres.pool -> adapter:adapter ->
    Queue_declaration.Chain_key.id -> plan -> outcome

  (** Also attach this correlation to every newly reserved step and callback
      in the same transaction. Existing IDs retain their original correlation,
      including absence. Provision the optional queue trace storage and grants. *)
  val submit_traced : trace:Framework_core.Trace_id.t ->
    pool:Framework_db.Postgres.pool -> adapter:adapter ->
    Queue_declaration.Chain_key.id -> plan -> outcome

  val status : pool:Framework_db.Postgres.pool -> adapter:adapter ->
    Queue_declaration.Chain_key.id -> plan -> outcome

  type observation = {chain:outcome; on_success:phase option; on_failure:phase option}

  (** Report the ordered steps and any reserved callbacks separately. A fully
      retired ID is tombstone evidence whose original plan is no longer available. *)
  val status_with_callbacks : pool:Framework_db.Postgres.pool -> adapter:adapter ->
    Queue_declaration.Chain_key.id -> plan -> observation

  (** Fresh-only composed submission. A refusal vetoes the containing work.
      Returned ordered step IDs remain provisional until outer work commits. *)
  val enqueue : pool:Framework_db.Postgres.pool -> work:Framework_db.Postgres.Unit_of_work.t ->
    adapter:adapter -> Queue_declaration.Chain_key.id -> plan ->
    (job_id list, Framework_db.Error.t) result

  (** Fresh-only traced reservation in the containing work, including trace
      rows for any callbacks. The returned step IDs remain provisional. *)
  val enqueue_traced : trace:Framework_core.Trace_id.t ->
    pool:Framework_db.Postgres.pool -> work:Framework_db.Postgres.Unit_of_work.t ->
    adapter:adapter -> Queue_declaration.Chain_key.id -> plan ->
    (job_id list, Framework_db.Error.t) result

  type canceller
  type cancellation_outcome = Cancelled | In_flight | Receipt_present | Unchanged of outcome

  (** Bind the reviewed operator login and read-only domain evidence adapter. *)
  val cancellation : pool:Framework_db.Postgres.pool ->
    lookup:(Framework_db.Postgres.Work.access -> operation_id:string ->
      (evidence option, Framework_db.Error.t) result) -> canceller

  (** Stop the exact chain's unreceipted waiting step, dormant suffix and
      dormant callbacks. Successful steps are retained. A leased step must first be recovered by
      the worker. If the operation reports an uncertain commit, use fresh
      [status] before taking any further action. *)
  val cancel : canceller -> Queue_declaration.Chain_key.id -> plan -> cancellation_outcome

  (** Route every step and configured callback through its stored destination.
      Ordinary chain producers and plans keep their original interfaces. *)
  module Routed : sig
    type step = Queue_chain_submission.Routed.step
    type evidence = {intent:routed_evidence; plan_digest:string}
    type adapter = {
      lookup : Framework_db.Postgres.Work.access -> operation_id:string ->
        (evidence option, Framework_db.Error.t) result;
      record : Framework_db.Postgres.Work.access -> operation_id:string -> job_id:int64 ->
        encoded_mode:string -> job_name:string -> job_version:int ->
        destination:Queue_declaration.Queue.t -> plan_digest:string ->
        (unit, Framework_db.Error.t) result;
    }

    (** Apply after standalone named routing and the existing chain layout. *)
    val routing_schema : Framework_db.Schema.action list

    val step : ?destination:Queue_declaration.Queue.t -> 'a Queue_declaration.job -> 'a -> step

    (** Resolve each destination from its override, the chain default, then
        the job default. All resolved destinations must be admitted. *)
    val plan : Queue_bootstrap.registry -> ?default:Queue_declaration.Queue.t ->
      ?on_success:step -> ?on_failure:step -> step list -> (routed_plan, Framework_db.Error.t) result

    val submitter : pool:Framework_db.Postgres.pool -> adapter:adapter -> Queue_bootstrap.registry ->
      Queue_chain_submission.Routed.submitter

    val submit : ?trace:Framework_core.Trace_id.t -> pool:Framework_db.Postgres.pool ->
      adapter:adapter -> Queue_declaration.Chain_key.id -> routed_plan -> observation
    val enqueue : ?trace:Framework_core.Trace_id.t -> pool:Framework_db.Postgres.pool ->
      work:Framework_db.Postgres.Unit_of_work.t -> adapter:adapter ->
      Queue_declaration.Chain_key.id -> routed_plan -> (job_id list, Framework_db.Error.t) result

    (** Keep the durable job identity, plan digest and destination in each
        retained marker. The lookup can inspect all ten reserved slots. *)
    val status : pool:Framework_db.Postgres.pool ->
      lookup:(Framework_db.Postgres.Work.access -> operation_id:string ->
        (evidence option, Framework_db.Error.t) result) ->
      Queue_declaration.Chain_key.id -> routed_plan -> observation

    type canceller
    val cancellation : pool:Framework_db.Postgres.pool ->
      lookup:(Framework_db.Postgres.Work.access -> operation_id:string ->
        (evidence option, Framework_db.Error.t) result) -> canceller
    val cancel : canceller -> Queue_declaration.Chain_key.id -> routed_plan -> cancellation_outcome
  end

end

(** Optional durable batches of independently runnable typed jobs. *)
module Job_batch : sig
  type step = Queue_batch_submission.step = Step : 'a Queue_declaration.job * 'a -> step
  type plan
  type callback = Success | Failure
  type progress = {
    pending:int;
    succeeded:int;
    failed:int;
    cancelled:int;
    callback:callback option;
  }
  type outcome =
    | Observed of progress | Not_observed | Retired | Conflict | Full
    | Commit_unknown | Indeterminate | Unavailable

  (** Compile 2–8 registered members and at most one callback of each kind. *)
  val plan : Queue_bootstrap.registry -> members:step list -> ?on_success:step ->
    ?on_failure:step -> unit -> (plan, Framework_db.Error.t) result

  (** Bind registry-scoped, submission-only application authority. *)
  val submitter : pool:Framework_db.Postgres.pool -> adapter:adapter -> Queue_bootstrap.registry ->
    Queue_batch_submission.submitter

  val submit : pool:Framework_db.Postgres.pool -> adapter:adapter ->
    Queue_declaration.Batch_key.id -> plan -> outcome
  val enqueue : pool:Framework_db.Postgres.pool -> work:Framework_db.Postgres.Unit_of_work.t ->
    adapter:adapter -> Queue_declaration.Batch_key.id -> plan ->
    (progress, Framework_db.Error.t) result

  (** A fresh admission stores the origin on every member and configured
      callback in the submitting transaction. Replay preserves the original
      trace, including absence. Requires the optional queue trace storage. *)
  val submit_traced : trace:Framework_core.Trace_id.t ->
    pool:Framework_db.Postgres.pool -> adapter:adapter -> Queue_declaration.Batch_key.id -> plan -> outcome
  val enqueue_traced : trace:Framework_core.Trace_id.t ->
    pool:Framework_db.Postgres.pool -> work:Framework_db.Postgres.Unit_of_work.t ->
    adapter:adapter -> Queue_declaration.Batch_key.id -> plan -> (progress, Framework_db.Error.t) result

  (** Observe confirmed member totals and the selected callback kind. The
      selected callback remains an ordinary receipt-backed queue job.
      [Retired] confirms prior use of the ID. Exact plan matching and progress
      are available while the aggregate is retained. *)
  val status : pool:Framework_db.Postgres.pool ->
    lookup:(Framework_db.Postgres.Work.access -> operation_id:string ->
      (evidence option, Framework_db.Error.t) result) ->
    Queue_declaration.Batch_key.id -> plan -> outcome

  type canceller
  type retirer
  type cancellation_outcome = Cancelled of progress | In_flight | Receipt_present | Unchanged of outcome
  type retirement_outcome = Deleted | Retention_pending | Retire_unchanged of outcome

  val cancellation : pool:Framework_db.Postgres.pool ->
    lookup:(Framework_db.Postgres.Work.access -> operation_id:string ->
      (evidence option, Framework_db.Error.t) result) -> canceller
  val retirement : pool:Framework_db.Postgres.pool ->
    lookup:(Framework_db.Postgres.Work.access -> operation_id:string ->
      (evidence option, Framework_db.Error.t) result) -> retirer

  (** Atomically cancel all unstarted or retry-waiting, receipt-free members
      and suppress callbacks. Refuse any outstanding lease. *)
  val cancel : canceller -> Queue_declaration.Batch_key.id -> plan -> cancellation_outcome

  (** Release a retained aggregate after all members and callbacks have
      ordinary prune evidence. Keep that evidence to prevent ID reuse. *)
  val retire : retirer -> Queue_declaration.Batch_key.id -> plan -> retirement_outcome

  type routed_plan

  module Routed : sig
    type step = Queue_batch_submission.Routed.step

    (** Live work has no archived phase. Maintenance records the locked terminal
        disposition in the same transaction that prunes the job. *)
    type evidence = {
      intent:routed_evidence;
      plan_digest:string;
      archived:Queue_lifecycle.archived_phase option;
    }
    type adapter = {
      lookup:Framework_db.Postgres.Work.access -> operation_id:string ->
        (evidence option, Framework_db.Error.t) result;
      record:Framework_db.Postgres.Work.access -> operation_id:string -> job_id:int64 ->
        encoded_mode:string -> job_name:string -> job_version:int ->
        destination:Queue_declaration.Queue.t -> plan_digest:string ->
        (unit, Framework_db.Error.t) result;
    }
    type canceller
    type retirer

    type member = {name:string; version:int; queue:Queue_declaration.Queue.t}
    type description = {members:member list; success:member option; failure:member option}

    val routing_schema : Framework_db.Schema.action list
    val step : ?destination:Queue_declaration.Queue.t -> 'a Queue_declaration.job -> 'a -> step
    val plan : Queue_bootstrap.registry -> ?default:Queue_declaration.Queue.t -> members:step list ->
      ?on_success:step -> ?on_failure:step -> unit -> (routed_plan, Framework_db.Error.t) result
    val describe : routed_plan -> description

    val submitter : pool:Framework_db.Postgres.pool -> adapter:adapter -> Queue_bootstrap.registry ->
      Queue_batch_submission.Routed.submitter

    val submit : pool:Framework_db.Postgres.pool -> adapter:adapter ->
      Queue_declaration.Batch_key.id -> routed_plan -> outcome
    val enqueue : pool:Framework_db.Postgres.pool -> work:Framework_db.Postgres.Unit_of_work.t ->
      adapter:adapter -> Queue_declaration.Batch_key.id -> routed_plan ->
      (progress, Framework_db.Error.t) result

    (** The same first-admission trace contract applies across all destinations. *)
    val submit_traced : trace:Framework_core.Trace_id.t ->
      pool:Framework_db.Postgres.pool -> adapter:adapter -> Queue_declaration.Batch_key.id -> routed_plan -> outcome
    val enqueue_traced : trace:Framework_core.Trace_id.t ->
      pool:Framework_db.Postgres.pool -> work:Framework_db.Postgres.Unit_of_work.t ->
      adapter:adapter -> Queue_declaration.Batch_key.id -> routed_plan -> (progress, Framework_db.Error.t) result

    val status : pool:Framework_db.Postgres.pool ->
      lookup:(Framework_db.Postgres.Work.access -> operation_id:string ->
        (evidence option, Framework_db.Error.t) result) ->
      Queue_declaration.Batch_key.id -> routed_plan -> outcome
    val cancellation : pool:Framework_db.Postgres.pool ->
      lookup:(Framework_db.Postgres.Work.access -> operation_id:string ->
        (evidence option, Framework_db.Error.t) result) -> canceller
    val retirement : pool:Framework_db.Postgres.pool ->
      lookup:(Framework_db.Postgres.Work.access -> operation_id:string ->
        (evidence option, Framework_db.Error.t) result) -> retirer
    val cancel : canceller -> Queue_declaration.Batch_key.id -> routed_plan -> cancellation_outcome
    val retire : retirer -> Queue_declaration.Batch_key.id -> routed_plan -> retirement_outcome
  end
end
