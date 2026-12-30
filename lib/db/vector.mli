(** Fixed pgvector declarations with bounded single-precision values. *)
type metric = L2 | Cosine
type mode = Exact | Hnsw
type column
type value
type search
type hit = {key : int64; distance : float}
type approval

(** Requires the independently approved release and source archive digest. *)
val approve : version:string -> source_sha384:string -> (approval,Error.t) result

(** Declare a non-null vector column of 1..1024 dimensions on a keyed table. *)
val column : key:int64 Query.Key.t -> name:string -> dimensions:int -> column

(** Copies finite inputs into their float32 representation and bounds the norm. *)
val input : column -> float array -> (value,Error.t) result

(** Restrict this input to an inclusive distance in the specified metric.
    Repeated filters on one metric retain the smaller maximum. *)
val within_distance : metric -> max_distance:float -> value -> (value,Error.t) result


(** [Exact] uses ascending distance and stable key order. [Hnsw] allows the
    planner to use approximate nearest neighbors. Cosine requires nonzero norm. *)
val nearest : column -> metric:metric -> mode:mode -> limit:int -> search

module Adapter : sig
  val version : string
  val table : column -> Query.table
  val name : column -> Identifier.t
  val dimensions : column -> int
  val search_column : search -> column
  val operator_class : metric -> string
  val accepts : search -> value -> bool
  val pin_table : column -> (unit,int64,[`Zero|`One|`Many]) Caqti.Template.Request.t
  val evidence : approval -> column -> tenant:Identifier.t option ->
    ((string * string * string * int * string * string option), bool, [`One]) Caqti.Template.Request.t *
    (string * string * string * int * string * string option)
  val request : search -> tenant:(Identifier.t * int64) option -> value ->
    ((string * int64 option * float option), (int64 * float), [`Zero|`One|`Many]) Caqti.Template.Request.t *
    (string * int64 option * float option)
  val results : search -> value -> (int64 * float) list -> (hit list,Error.t) result
end
