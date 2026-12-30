val valid_version : string -> bool
type t
type manifest
val create : version:string -> name:string -> up:Framework_db.Schema.action list ->
  down:Framework_db.Schema.action list option -> t
val manifest : t list -> manifest
val entries : manifest -> t list
val version : t -> string
val name : t -> string
val checksum : t -> string
val up : t -> Framework_db.Schema.action list
val down : t -> Framework_db.Schema.action list option

type verification_error = Invalid_target | Not_compiled | Checksum_mismatch

(** Verify a caller's optional pin against this binary's manifest without I/O. *)
val verify : manifest -> version:string option -> checksum:string option ->
  (t option, verification_error) result
val verification_diagnostic : verification_error -> string * string
