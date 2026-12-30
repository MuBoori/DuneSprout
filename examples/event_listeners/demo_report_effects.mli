(** Checked bindings for the two original demo report listener declarations. *)
val bindings : Queue_bootstrap.binding list
val registrations : Queue_worker.registration list
val resolve : name:string -> version:int64 -> Queue_maintenance.registration option
