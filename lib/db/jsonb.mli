(** JSONB values retain the original validated input bytes. Reading from
    PostgreSQL yields its JSONB display representation. *)
type t

(** Maximum byte length before and after JSONB storage, independent of
    any smaller bound declared for an individual SQL column. *)
val maximum_bytes : int

(** Validates a single JSON value, with bounded nesting, container width,
    strings, decoded UTF-8, and decimal expansion. Rejects duplicate members
    and NUL, which PostgreSQL JSONB cannot faithfully store. *)
val of_string : string -> (t, Error.t) result
val to_string : t -> string

(** A bounded, UTF-8 top-level member name or string-array element. *)
type key
val key_max_bytes : int
val key_of_string : string -> (key, Error.t) result
val key_to_string : key -> string
