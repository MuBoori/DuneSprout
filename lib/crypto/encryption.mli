type 'p key
type 'p keyring
type 'p envelope

val generate_key : Runtime.t -> 'p Purpose.t -> id:Key_id.t -> ('p key, Error.t) result
val key_id : 'p key -> Key_id.t
val destroy_key : 'p key -> unit
val keyring : current:'p key -> previous:'p key list -> ('p keyring, Error.t) result
val seal : Runtime.t -> 'p keyring -> context:string -> string -> ('p envelope, Error.t) result
val open_ : Runtime.t -> 'p keyring -> context:string -> 'p envelope -> (string, Error.t) result
val envelope_to_bytes : 'p envelope -> string
val envelope_of_bytes : 'p Purpose.t -> string -> ('p envelope, Error.t) result

val encryption_key_of_master : Runtime.t -> 'p Purpose.t -> id:Key_id.t -> bytes -> ('p key, Error.t) result
val encryption_key_to_master : Runtime.t -> 'p key -> (Key_id.t * bytes, Error.t) result
