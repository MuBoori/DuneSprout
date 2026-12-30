type t
type delivery_state = Live of Queue_lifecycle.phase | Pruned
type delivery = {slot:int; order:int; listener:string; version:int; state:delivery_state; receipt_present:bool}
type outcome = Committed of delivery list | Not_observed | Conflict | Invalid | Full
             | Commit_unknown | Indeterminate | Unavailable

val bind : pool:Framework_db.Postgres.pool -> Queue_bootstrap.registry -> (t,Queue_bootstrap.registry_error) result
val valid_event_id : string -> bool
val publish : t -> event_id:string -> Demo_report_plan.mode -> outcome

(** Fresh listeners inherit the trace. Publication authority still comes from the bound service. *)
val publish_traced : trace:Framework_core.Trace_id.t -> t -> event_id:string -> Demo_report_plan.mode -> outcome

val status : t -> event_id:string -> Demo_report_plan.mode -> outcome
