(** Opt-in pgvector declarations and scoped reads. *)
type metric = Framework_db.Vector.metric = L2 | Cosine
type mode = Framework_db.Vector.mode = Exact | Hnsw
type column = Framework_db.Vector.column
type value = Framework_db.Vector.value
type search = Framework_db.Vector.search
type hit = Framework_db.Vector.hit = {key : int64; distance : float}
type approval = Framework_db.Vector.approval

val approve : version:string -> source_sha384:string -> (approval,Framework_db.Error.t) result
val column : key:int64 Framework_db.Query.Key.t -> name:string -> dimensions:int -> column
val input : column -> float array -> (value,Framework_db.Error.t) result

(** Restrict this input to an inclusive distance in the specified metric.
    Repeated filters on one metric retain the smaller maximum. *)
val within_distance : metric -> max_distance:float -> value -> (value,Framework_db.Error.t) result

val nearest : column -> metric:metric -> mode:mode -> limit:int -> search

module Schema = Framework_db.Schema.Vector
module Public = Framework_db.Postgres.Vector_read
val tenant : Framework_db.Postgres.Tenant.access -> approval -> search -> value ->
  (hit list,Framework_db.Error.t) result
val shared_tenant : Framework_db.Postgres.Shared_tenant.read Framework_db.Postgres.Shared_tenant.access ->
  approval -> search -> value -> (hit list,Framework_db.Error.t) result
