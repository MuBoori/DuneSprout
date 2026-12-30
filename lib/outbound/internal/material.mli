(** Per-endpoint trust material, read and validated once at startup (S1, S2).
    The exact bytes and their SHA-256 digests stay in memory; changing a root
    or CRL needs a restart. *)

type ready = { root : string; root_sha256 : string; crl : string option; crl_sha256 : string option }
type state = Ready of ready | Disabled of Error.disabled_reason

(** [frame r] is the helper's stdin material: the root DER and the CRL DER
    (empty when there is none), each after a 32-bit big-endian length. *)
val frame : ready -> string
