val prune : pool:Framework_db.Postgres.pool -> limit:int -> Queue_maintenance.report
val resolve_registered : name:string -> version:int64 -> Queue_maintenance.registration option
