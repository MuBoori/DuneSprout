(** Bounded, immutable language preferences shared by application text and
    validation messages. *)
type t

val max_bytes : int
val max_ranges : int

(** Validate and lowercase a language tag of at most 35 ASCII bytes. *)
val locale : string -> string option

(** Parse at most 16 ranges in 256 bytes. Invalid ranges are ignored. A duplicate range uses its highest
    quality unless an occurrence has zero quality, which excludes that range. Absent and oversized inputs produce no preferences. *)
val parse : string option -> t

(** Combine ordered HTTP field occurrences within the same aggregate limits,
    including one comma between occurrences. *)
val of_fields : string list -> t

(** Try a normalized exact tag, then its parents, most specific first.
    Invalid tags yield [None] without calling [find]. *)
val find_parent : (string -> 'a option) -> string -> 'a option

(** Prefer higher quality, preserving input order for ties. The wildcard
    considers unnamed alternatives, favoring the fallback tag. Named zero
    qualities exclude matching candidates unless a more specific positive
    range applies. If no candidate is usable, return the authored fallback. *)
val select : fallback:(string * 'a) -> find:(string -> 'a option) -> alternatives:(unit -> string list) -> t -> 'a
