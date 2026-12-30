type limits
val limits : ?slots:int -> ?max_jobs:int -> ?max_seconds:int -> unit ->
  (limits, Framework_db.Error.t) result

type stop_reason =
  | Job_limit | Time_limit | Requested | Database_error | Repair_required | Indeterminate
  | Already_running | Handler_failures
type summary = {
  selected:int; succeeded:int; rejected:int; released:int; terminalized:int;
  lost:int; unknown:int; errors:int; failed:int; stop_reason:stop_reason;
}

(** Recognize Eio cancellation, [Sys.Break], [Out_of_memory] and
    [Stack_overflow], including inside [Eio.Exn.Multiple] and
    [Fun.Finally_raised] wrappers at any depth. Matches the semantics of the
    console shutdown classifier. *)
val is_shutdown : exn -> bool

(** Dispatch one run on the calling Eio domain. Selected counts confirmed claims
    and terminalized rows, plus positively identified candidates requiring repair. Released includes a confirmed final-attempt exhaustion.
    A concurrent process-local invocation returns Already_running. Unknown counts
    ambiguous commits and interrupted owned transactions.

    A handler exception that [is_shutdown] does not recognize is contained to
    its job: the worker has reported [Failed] and abandoned the lease, so the
    lease expiry and existing attempt accounting decide retry or exhaustion.
    [failed] counts these attempts. The outcome counters partition the
    settled attempts: an attempt whose commit outcome is uncertain, whose
    ownership check failed or whose lease was lost is counted in [unknown],
    [errors] or [lost] instead, even if its handler then raised, and does not
    count toward the bound. The eighth contained failure in one run stops
    admissions with [Handler_failures]. Shutdown and fatal exceptions
    propagate with their backtrace after the run's active slots unwind. *)
val run : clock:_ Eio.Time.Mono.t -> stop:unit Eio.Promise.t -> limits -> Queue_worker.t -> summary

(** CLI bootstrap only. Scope the process SIGINT/SIGTERM handlers to the callback. *)
val with_signals : (unit Eio.Promise.t -> 'a) -> 'a
