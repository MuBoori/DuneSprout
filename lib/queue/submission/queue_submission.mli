(** Application authority to submit one typed standalone job to its bound queue. *)
type 'a submitter = 'a Queue_submission_capability.submitter
type outcome = Queue_submission_capability.outcome =
  | Accepted | Active_duplicate | Conflict | Invalid | Full
  | Commit_unknown | Indeterminate | Unavailable | Closed

(** [Accepted] means a live producer confirmed the requested intent (possibly
    already committed or pruned), or a scoped fake recorded the call.
    [Commit_unknown] means PostgreSQL may have committed. Reconcile using
    the original operation ID through the reviewed service before retrying.
    [Indeterminate] means evidence did not establish the outcome. *)
val submit : 'a submitter -> operation_id:string -> 'a -> delay_ms:int64 -> outcome
