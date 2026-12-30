type 'p private_key
type 'p public_key
type 'p signature

val generate : Runtime.t -> 'p Purpose.t -> id:Key_id.t -> ('p private_key * 'p public_key, Error.t) result
val public_key_to_bytes : Runtime.t -> 'p public_key -> (string, Error.t) result
val public_key_of_bytes : Runtime.t -> 'p Purpose.t -> id:Key_id.t -> string -> ('p public_key, Error.t) result
val private_key_id : 'p private_key -> Key_id.t
val public_key_id : 'p public_key -> Key_id.t
val sign : Runtime.t -> 'p Purpose.t -> 'p private_key -> string -> ('p signature, Error.t) result
val verify : Runtime.t -> 'p Purpose.t -> 'p public_key -> message:string -> 'p signature -> (bool, Error.t) result
val signature_to_bytes : 'p signature -> string
val signature_of_bytes : 'p Purpose.t -> string -> ('p signature, Error.t) result
val destroy_private_key : 'p private_key -> unit
val destroy_public_key : 'p public_key -> unit

val private_key_of_seed : Runtime.t -> 'p Purpose.t -> id:Key_id.t -> bytes -> ('p private_key * 'p public_key, Error.t) result
val private_key_to_seed : Runtime.t -> 'p private_key -> (Key_id.t * bytes, Error.t) result
