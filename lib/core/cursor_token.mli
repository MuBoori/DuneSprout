(** Bounded canonical unpadded base64url carried on a pagination request.
    Parsing checks syntax. The repository authenticates the token. *)
type t
val max_bytes : int
val of_string : string -> (t, string) result
val to_string : t -> string
