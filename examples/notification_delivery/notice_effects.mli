(** Delivery and retention for the frozen v1 inbox job. A worker verifies the
    occurrence, queue delivery and preassigned inbox row, then records the
    delivery timestamp and unique receipt in the same fenced unit. Retention
    validates the pair and marks the original queue job on its delivery. *)
val bindings : Queue_bootstrap.binding list
val registrations : Queue_worker.registration list
val resolve : name:string -> version:int64 -> Queue_maintenance.registration option
