(** Reviewed retry for the retained demo work item declaration. *)
type request
type result_state =
  | Recorded of {source_job_id:int64; target_job_id:int64}
  | Forgotten of {source_job_id:int64; target_job_id:int64}
  | Not_observed | Not_eligible | Not_retired | Conflict | Full | Lineage_full
  | Indeterminate | Commit_unknown | Unavailable

val request : source_job_id:string -> operation_id:string -> request option

(** Submit a fresh immediate job and record lineage in one transaction. The
    original must be retained, exhausted, and have no receipt. *)
val retry : pool:Framework_db.Postgres.pool -> Queue_bootstrap.registry -> request -> result_state

(** Read exact current lineage without locking a job or reserving capacity. *)
val status : pool:Framework_db.Postgres.pool -> request -> result_state

(** Forget one exact record after its horizon and verified pruning of both
    queue rows. The two work items and their operation identifiers remain. *)
val forget : pool:Framework_db.Postgres.pool -> request -> result_state
