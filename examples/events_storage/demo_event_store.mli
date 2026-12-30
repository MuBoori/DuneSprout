open Framework_db
type header = (int64 * string) * ((string * int64) * (int64 * int64))
type delivery = ((int64 * string) * (int64 * int64 option)) *
                ((int64 * int64) * ((string * int64) * (string * int64)))
val occurrence : (string, header, [`Zero | `One]) Query.t
val deliveries : (int64, delivery, [`Zero | `One | `Many]) Query.t
val acquire : Postgres.Work.access -> (int64, Error.t) result
val capacity : int64
val create_occurrence : Postgres.Work.access -> key:string -> event_name:string -> event_version:int64 ->
  payload:string -> count:int64 -> retained:int64 -> (int64, Error.t) result
val record_delivery : Postgres.Work.access -> occurrence:int64 -> slot:int -> order:int -> listener:string ->
  version:int -> job:string -> job_version:int -> key:string -> job_id:int64 -> (int64,Error.t) result
val verify_key_owners : Postgres.Work.access -> Queue_declaration.occurrence_id -> int64 option ->
  int list -> (unit, Error.t) result
val state : Postgres.Work.access -> job_id:int64 -> payload:string -> pruned:int64 option -> receipt:bool ->
  Queue_producer.Batch.present option -> (Queue_lifecycle.phase option, Error.t) result
