(** A correlation identifier contains 128 bits and grants no authority. *)
type t

(** Canonical lowercase hexadecimal, exactly 32 bytes. *)
val to_string : t -> string

(** Fixed field name and canonical identifier for structured logs. *)
val log_field : t -> string * string

(** Reviewed transport and persistence adapters. *)
module Adapter : sig
  val of_bytes : string -> t option
  val of_storage : string -> t option
end
