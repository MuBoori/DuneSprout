type t
type mode = Summary | Count
type outcome = Queue_producer.outcome =
  | Committed of {phase : Queue_lifecycle.phase; receipt_present : bool}
  | Committed_pruned of {receipt_present : bool}
  | Not_observed | Conflict | Indeterminate | Invalid | Full | Commit_unknown | Unavailable

val job : mode Queue_declaration.job
val bind : pool:Framework_db.Postgres.pool -> Queue_bootstrap.registry ->
  (t, Queue_bootstrap.registry_error) result
val valid_request : operation_id:string -> delay_ms:int64 -> bool
val submit : t -> operation_id:string -> mode -> delay_ms:int64 -> outcome
val status : t -> operation_id:string -> mode -> delay_ms:int64 -> outcome

val with_admission : t -> work:Framework_db.Postgres.Unit_of_work.t ->
  (Queue_producer.admission -> ('b, Framework_db.Error.t) result) -> ('b, Framework_db.Error.t) result
val enqueue : t -> Queue_producer.admission -> work:Framework_db.Postgres.Unit_of_work.t ->
  Queue_producer.operation_id -> delay:Queue_producer.delay -> mode ->
  (Queue_producer.job_id, Framework_db.Error.t) result
