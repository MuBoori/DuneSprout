type private_key
type public_key
type ciphertext
type shared_secret

val generate : Runtime.t -> id:Key_id.t -> (private_key * public_key, Error.t) result
val public_key_to_bytes : Runtime.t -> public_key -> (string, Error.t) result
val public_key_of_bytes : Runtime.t -> id:Key_id.t -> string -> (public_key, Error.t) result
val private_key_id : private_key -> Key_id.t
val public_key_id : public_key -> Key_id.t
val ciphertext_to_bytes : ciphertext -> string
val ciphertext_of_bytes : string -> (ciphertext, Error.t) result
val encapsulate : Runtime.t -> public_key -> (ciphertext * shared_secret, Error.t) result
(* A correctly sized modified ciphertext yields an implicit-rejection secret. *)
val decapsulate : Runtime.t -> private_key -> ciphertext -> (shared_secret, Error.t) result
val equal_secret : Runtime.t -> shared_secret -> shared_secret -> (bool, Error.t) result
val destroy_private_key : private_key -> unit
val destroy_public_key : public_key -> unit
val destroy_shared_secret : shared_secret -> unit

val private_key_of_seed : Runtime.t -> id:Key_id.t -> bytes -> (private_key * public_key, Error.t) result
val private_key_to_seed : Runtime.t -> private_key -> (Key_id.t * bytes, Error.t) result
