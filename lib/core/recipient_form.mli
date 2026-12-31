(** The application fields in an authenticated recipient URL-encoded form.
    These limits do not describe sign-in, JSON or multipart requests. *)
val max_fields : int
val max_name_bytes : int
val max_value_bytes : int
val max_body_bytes : int
val csrf_field : string

type name_error = Too_many_fields | Invalid_name | Reserved_name | Duplicate_name

(** Check names without the framework-provided CSRF field. *)
val check_names : string list -> (unit, name_error) result

(** Opt in to a larger URL-encoded envelope by bounding each field in
    decoded bytes. The existing compact envelope remains the default. *)
module Extended : sig
  val max_fields : int
  val max_value_bytes : int
  val max_total_value_bytes : int
  val max_body_bytes : int
  type t
  type error = Name of name_error | Invalid_size
  val declare : (string * int) list -> (t, error) result
  val names : t -> string list

  (** Checks present fields for membership, uniqueness, UTF-8 and byte
      limits. The bound schema determines which fields are required. *)
  val accepts : t -> (string * string) list -> bool
end
