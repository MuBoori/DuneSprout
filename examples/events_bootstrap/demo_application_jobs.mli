val registry : (Queue_bootstrap.registry, Queue_bootstrap.registry_error) result
val worker : pool:Framework_db.Postgres.pool -> (Queue_worker.t, Queue_bootstrap.registry_error) result
val prune : pool:Framework_db.Postgres.pool -> limit:int -> Queue_maintenance.report
