(** Immutable UTF-8 text admitted under explicit byte and Unicode scalar bounds. *)

type t
type limits
type form = NFC | NFKC
type error = Invalid_limits | Byte_limit | Scalar_limit | Invalid_utf8 of int

val maximum_bytes : int
val maximum_scalars : int

(** Both bounds are inclusive and may be zero. Bounds above the corresponding
    package maxima or below zero are invalid. *)
val limits : max_bytes:int -> max_scalars:int -> (limits, error) result

(** Check the byte limit before scanning and preserve the admitted input
    bytes, including a leading BOM or embedded NUL. An invalid UTF-8 error
    carries the zero-based byte offset of the malformed sequence. *)
val of_string : limits -> string -> (t, error) result
val to_string : t -> string
val length_bytes : t -> int

(** Count Unicode scalar values. Combining characters count separately. *)
val length_scalars : t -> int

(** The Unicode data version used for normalization. *)
val unicode_version : string

(** Normalize using the original value's bounds. NFC performs canonical
    composition. NFKC also applies compatibility mappings and can erase
    distinctions or introduce ASCII punctuation. *)
val normalize : form -> t -> (t, error) result
