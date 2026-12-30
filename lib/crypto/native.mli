type context
type secret

val create_context : unit -> context option
val close_context : context -> unit
val destroy_secret : secret -> unit
val owns_secret : context -> secret -> bool
val token_create : context -> secret option
val token_parse : context -> string -> secret option
val token_digest : context -> secret -> string -> string option
val token_matches : context -> secret -> string -> string -> bool option
val token_to_wire : context -> secret -> string option

type profile = Kem768 | Dsa65
type key
type shared

val generate : context -> profile -> string option -> (key * key, Error.t) result
val import_public : context -> profile -> string -> (key, Error.t) result
val export_public : context -> key -> (string, Error.t) result
val export_seed : context -> key -> (bytes, Error.t) result
val key_owned : context -> key -> bool
val key_destroy : key -> unit
val shared_owned : context -> shared -> bool
val shared_destroy : shared -> unit
val encapsulate : context -> key -> (string * shared, Error.t) result
val decapsulate : context -> key -> string -> (shared, Error.t) result
val equal_shared : context -> shared -> shared -> (bool, Error.t) result
val sign_message : context -> key -> string -> string -> (string, Error.t) result
val verify_message : context -> key -> string -> string -> string -> (bool, Error.t) result
val password_hash : context -> string -> (string * string, Error.t) result
val password_verify : context -> string -> string -> string -> (bool, Error.t) result

val password_candidate_hash : context -> string -> (string * string, Error.t) result
val password_candidate_verify : context -> string -> string -> string -> (bool, Error.t) result

type master
val master_create : context -> string option -> (master, Error.t) result
val master_owned : context -> master -> bool
val master_destroy : master -> unit
val master_export : context -> master -> (bytes, Error.t) result
val envelope_seal : context -> master -> string * string * string -> string -> (string, Error.t) result
val envelope_open : context -> master -> string * string * string -> string -> (string, Error.t) result
