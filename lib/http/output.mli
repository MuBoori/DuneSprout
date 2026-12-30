type t
exception Already_started
val create : write:(claim:(unit -> unit) -> Reply.wire -> unit) -> t
val started : t -> bool
val send : t -> authorize:(unit -> unit) -> Reply.wire -> unit
