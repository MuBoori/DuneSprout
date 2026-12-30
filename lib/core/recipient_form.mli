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
