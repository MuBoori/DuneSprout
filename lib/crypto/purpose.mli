type 'p t

type 'p purpose = 'p t

module Make (_ : sig val name : string end) () : sig
  type t
  val value : t purpose
end

val name : 'p t -> string
