module Admission : sig
  type t
  val create : workers:int -> max_waiting:int -> (t, Error.t) result
end

type t

val with_pool :
  domain_mgr:_ Eio.Domain_manager.t -> ?admission:Admission.t -> workers:int -> max_waiting:int ->
  (t -> ('a, Error.t) result) -> ('a, Error.t) result

val check : t -> (unit, Error.t) result

(** [fn] runs on a dedicated executor domain, and may capture only immutable
    inputs or synchronized native handles. If the caller abandons a completed
    result, [dispose] runs once on the owner domain before admission is returned.
    Disposal must be nonblocking. *)
val run : t -> (unit -> 'a) -> dispose:('a -> unit) -> ('a, Error.t) result
