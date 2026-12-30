type 'p t
type 'p digest

val create : Runtime.t -> 'p Purpose.t -> ('p t, Error.t) result
val parse : Runtime.t -> 'p Purpose.t -> string -> ('p t, Error.t) result
val digest : Runtime.t -> 'p t -> ('p digest, Error.t) result
val digest_to_string : 'p digest -> string
val digest_of_string : 'p Purpose.t -> string -> ('p digest, Error.t) result
val matches : Runtime.t -> 'p t -> 'p digest -> (bool, Error.t) result
val token_to_wire : Runtime.t -> 'p t -> (string, Error.t) result
