val prepare : Framework_db.Postgres.Work.access -> job_id:int64 -> operation_id:string ->
  encoded_payload:string -> ((unit -> (unit, Framework_db.Error.t) result), Framework_db.Error.t) result
