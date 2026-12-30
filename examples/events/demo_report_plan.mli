type mode = Summary | Count
val event : mode Event_bootstrap.event
val plan : mode Event_plan.t
val index_job : mode Queue_declaration.job
val audit_job : mode Queue_declaration.job
val encode : mode -> string
val decode : string -> mode option
