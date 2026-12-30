type t

val with_runtime :
  domain_mgr:_ Eio.Domain_manager.t -> ?admission:Worker.Admission.t -> ?workers:int -> ?max_waiting:int ->
  (t -> ('a, Error.t) result) -> ('a, Error.t) result

val worker : t -> Worker.t
val context : t -> Native.context
val check : t -> (unit, Error.t) result

val run : t -> ?dispose:('a -> unit) -> (unit -> ('a, Error.t) result) -> ('a, Error.t) result

module Key : sig
  type key
  val id : key -> Key_id.t
  val destroy : key -> unit
  val generate : t -> Native.profile -> id:Key_id.t -> string option -> (key * key, Error.t) result
  val of_seed : t -> Native.profile -> id:Key_id.t -> length:int -> bytes -> (key * key, Error.t) result
  val of_public : t -> Native.profile -> id:Key_id.t -> length:int -> string -> (key, Error.t) result
  val use : t -> key -> ?dispose:('a -> unit) ->
    (Native.context -> Native.key -> ('a, Error.t) result) -> ('a, Error.t) result
  val public_bytes : t -> key -> (string, Error.t) result
  val seed : t -> key -> (Key_id.t * bytes, Error.t) result
end
