(** Reviewed PostgreSQL jobs. Each stable operation ID identifies one intent
    across all jobs. Effects may use only the supplied transactional access.
    Do not perform external I/O. The worker commits the effect and receipt
    together and skips the effect if a retry finds the receipt. *)
open Framework_db
type job
type handler = Postgres.Work.access -> operation_id:string -> job_id:int64 ->
  (unit, Error.t) result

(** Versioned name must fit the 32-byte enum codec (name:version).
    Invalid declarations raise Invalid_argument at startup. *)
val job : name:string -> version:int -> handle:handler -> job
val schema : Schema.action list
val registry : job list -> Queue_bootstrap.declaration list -> Queue_bootstrap.binding list ->
  (Queue_bootstrap.registry, Queue_bootstrap.registry_error) result

(** Enqueue before other domain locks on this work. A duplicate or invalid
    request vetoes the transaction. The returned id is provisional until commit. *)
val dispatch : job list -> pool:Postgres.pool -> work:Postgres.Unit_of_work.t ->
  job -> operation_id:string -> (int64, Error.t) result

(** Read a local effect receipt in the current transaction. Supply the ID
    from an authorized domain row. Missing, mismatched or retired intent is
    an error. [Ok false] means no receipt, not a guarantee of eventual success. *)
val receipt_present : job list -> Postgres.Work.access -> job ->
  operation_id:string -> job_id:int64 -> (bool, Error.t) result

(** Standalone dispatch owns its transaction. Use status after Commit_unknown. *)
val dispatch_now : job list -> pool:Postgres.pool -> job -> operation_id:string -> Queue_producer.outcome
val status : job list -> pool:Postgres.pool -> job -> operation_id:string -> Queue_producer.outcome

(** Claim at most one delivery for the exact registered name and version. *)
val work_once : job list -> pool:Postgres.pool -> name:string -> version:int ->
  (string, Error.t) result
