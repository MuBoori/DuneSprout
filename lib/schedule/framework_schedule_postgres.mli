(** Reviewed application composition. The same dedicated runtime pool owns
    scheduler state, queue admission and the job's typed producer adapter. *)
type 'a t

val schema : Framework_db.Schema.action list
val provision : 'a Framework_schedule.t -> Framework_db.Schema.action

val bind : pool:Framework_db.Postgres.pool -> Queue_bootstrap.registry ->
  'a Framework_schedule.t -> Queue_producer.adapter -> ('a t, Queue_bootstrap.registry_error) result

type receipt = {minute:int64; job_id:int64}
type outcome = Disabled | Maintenance | Not_due | Window_elapsed
  | Dispatched of receipt | Already_dispatched of receipt
type observation = Recorded of receipt | Not_observed | Evidence_expired
type error = Database of Framework_db.Error.t | Commit_unknown of int64 option

(** Perform one turn on the primary, at database UTC time. A disabled or
    unprovisioned slot never queues work. A changed compiled pin fails closed. *)
val run : 'a t -> (outcome, error) result

type 'id identified_error =
  | Installation_changed
  | Identified_error of { identity:'id option; cause:error }

(** Bind the result and any uncertain commit to an identity read on the
    scheduler's transaction after acquiring its slot lock. Validate the same
    identity again before a successful callback may commit. *)
val run_identified : 'a t ->
  identify:(Framework_db.Postgres.Work.access -> ('id, Framework_db.Error.t) result) ->
  same:('id -> 'id -> bool) -> ('id * outcome, 'id identified_error) result


(** Reconcile a particular minute on a fresh primary transaction. The most
    recent 32 dispatch receipts are retained independently of queue pruning. *)
val status : 'a t -> minute:int64 -> (observation, error) result


(** Reconcile from a distinct SELECT-only primary login. The pinned slot and
    retained receipts are read in one bounded snapshot without row locks. *)
val observe : pool:Framework_db.Postgres.pool -> 'a Framework_schedule.t -> minute:int64 ->
  (observation, error) result


(** Check an installation marker before reading the slot and receipts in the
    same verified primary's repeatable read-only snapshot. *)
val observe_identified : pool:Framework_db.Postgres.pool -> 'a Framework_schedule.t -> minute:int64 ->
  admission:('p, 'id, [`Zero | `One]) Framework_db.Query.Read.t -> params:'p ->
  admit:('id option -> bool) -> ('id option * observation option, error) result
