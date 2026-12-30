(** Read the frozen v1 delivery's projection and receipt under its job lock, or
    the submission gate for pruned jobs. Caller supplies verified domain IDs. *)
val observe_effect : Framework_db.Postgres.Work.access -> slot:int -> delivery_id:int64 ->
  report_id:int64 -> (bool, Framework_db.Error.t) result
