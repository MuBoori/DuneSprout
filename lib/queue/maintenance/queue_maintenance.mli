(** The maintenance credential owns only retention and its domain marker. *)
type adapter =
  Framework_db.Postgres.Work.access -> operation_id:string -> job_id:int64 ->
  phase:Queue_lifecycle.terminal -> (unit, Framework_db.Error.t) result

type stop = Empty | Limit | Retention_blocked | Repair_required | Indeterminate | Unavailable | Invalid_limit
type report = {pruned : int; stop : stop}

val valid_limit : int -> bool

(** Each row is marked and removed in one transaction. [pruned] counts only
    confirmed transactions. The oldest due job determines the next adapter. *)
val prune : pool:Framework_db.Postgres.pool ->
  resolve:(name:string -> version:int64 -> adapter option) -> limit:int -> report

type registration = Register : 'a Queue_declaration.job * adapter -> registration

(** Resolve the exact name, version and key family of each retained job.
    Missing adapters block retention. A mismatched registration or key
    requests repair without invoking the adapter. *)
val prune_registered : pool:Framework_db.Postgres.pool ->
  resolve:(name:string -> version:int64 -> registration option) -> limit:int -> report

type routed_adapter = Framework_db.Postgres.Work.access -> operation_id:string -> job_id:int64 ->
  phase:Queue_lifecycle.terminal -> destination:Queue_declaration.Queue.t ->
  (unit, Framework_db.Error.t) result
type routed_registration = Routed : 'a Queue_declaration.job * routed_adapter -> routed_registration

(** Resolve ordinary and routed cohorts separately. The routed adapter
    receives the validated stored destination while the job is locked. *)
val prune_with_routes : pool:Framework_db.Postgres.pool ->
  resolve:(name:string -> version:int64 -> registration option) ->
  resolve_routed:(name:string -> version:int64 -> routed_registration option) -> limit:int -> report

(** Select a separate resolver for routed chain rows, whose logical identities
    can overlap with standalone named jobs during rollout. *)
val prune_with_routed_chains : pool:Framework_db.Postgres.pool ->
  resolve:(name:string -> version:int64 -> registration option) ->
  resolve_routed:(name:string -> version:int64 -> routed_registration option) ->
  resolve_routed_chain:(name:string -> version:int64 -> routed_registration option) ->
  limit:int -> report

type routed_batch_adapter = Framework_db.Postgres.Work.access -> operation_id:string -> job_id:int64 ->
  phase:Queue_lifecycle.archived_phase -> destination:Queue_declaration.Queue.t ->
  (unit, Framework_db.Error.t) result
type routed_batch_registration =
  | Routed_batch : 'a Queue_declaration.job * routed_batch_adapter -> routed_batch_registration

(** Named batches use their own logical resolver and immutable header pins. *)
val prune_with_routed_jobs : pool:Framework_db.Postgres.pool ->
  resolve:(name:string -> version:int64 -> registration option) ->
  resolve_routed:(name:string -> version:int64 -> routed_registration option) ->
  resolve_routed_chain:(name:string -> version:int64 -> routed_registration option) ->
  resolve_routed_batch:(name:string -> version:int64 -> routed_batch_registration option) ->
  limit:int -> report

type failure = Rejected | Exhausted | Quarantined of Queue_lifecycle.quarantine_reason

type failed_job = private {
  id : int64;
  job : (string * int) option;
  failure : failure;
  attempts : int;
  failed_at : Framework_db.Db_time.t;
  prune_after : Framework_db.Db_time.t;
}

type failed_request
type failed_page = private {jobs : failed_job list; next_before : int64 option}

(** Limits accept 1–32. [before] is an exclusive positive job ID. *)
val failed_request : ?before:int64 -> limit:int -> unit ->
  (failed_request, [ `Invalid_limit | `Invalid_before ]) result

(** A primary read of retained failures in descending ID order. The query
    reads no payload, operation key, lock slot, trace or receipt. Known job
    names and versions are resolved against the compiled registry. An
    unregistered job has [job=None]. No lock or mutation is requested. *)
val failed : pool:Framework_db.Postgres.pool -> registry:Queue_bootstrap.registry ->
  failed_request -> (failed_page, Framework_db.Error.t) result
