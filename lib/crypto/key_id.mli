type t

val make : string -> (t, Error.t) result
val to_string : t -> string
