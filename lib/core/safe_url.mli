type t
val of_string : string -> (t, string) result
(** A local root-relative URL, excluding ambiguous origin-changing forms. *)

val to_string : t -> string

(** Canonical local route path of at most 256 ASCII bytes, composed of
    nonempty unreserved segments other than dot and dot-dot. Root is valid. *)
val is_static_path : string -> bool

(** Build a numbered page link from a canonical local route path and two
    positive integers. Query parameters have a fixed spelling and order. *)
val with_page : t -> page:int -> per_page:int -> (t, string) result

val with_cursor : t -> Cursor_token.t -> (t, string) result
