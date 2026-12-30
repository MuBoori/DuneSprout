type t
type repository = t
type note = {id : int64; key : string; body : string}
val layout : Framework_db.Schema.Tenant_v1.t
val bind : pool:Framework_db.Postgres.pool -> login:string -> tenant_id:int64 -> (t,Framework_db.Error.t) result

(** Use the same tenant and exact bound pool within an existing unit. *)
val in_work : t -> Framework_db.Postgres.Unit_of_work.t -> t
val list : t -> (note list,Framework_db.Error.t) result
val find : t -> int64 -> (note option,Framework_db.Error.t) result
val create : t -> key:string -> body:string -> (note,Framework_db.Error.t) result
val update : t -> int64 -> body:string -> (bool,Framework_db.Error.t) result
val remove : t -> int64 -> (bool,Framework_db.Error.t) result

module Standby : sig
  type reader = Framework_db.Postgres.Tenant_standby.reader
  type t
  type fence
  type 'a confirmed = Fenced of 'a * fence | Committed_without_fence of 'a
  type read_error = Fence_lag | Fence_refused | Read_failed of Framework_db.Error.t

  val bind : pool:Framework_db.Postgres.pool -> login:string -> login_oid:int64 -> tenant_id:int64 ->
    (reader, Framework_db.Error.t) result
  val approve : writer:repository -> reader:reader -> system_identifier:string -> timeline:int64 ->
    (t, Framework_db.Error.t) result
  val run_fenced : t -> (Framework_db.Postgres.Unit_of_work.t -> ('a, Framework_db.Error.t) result) ->
    ('a confirmed, Framework_db.Error.t) result
  val find_after : t -> fence -> int64 -> (note option, read_error) result
end
