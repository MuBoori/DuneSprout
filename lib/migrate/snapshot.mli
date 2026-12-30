(** A reviewed schema and seed baseline for an ordered prefix of a compiled
    migration manifest. Pin each released checksum independently of the manifest. *)
type t

val create : name:string -> prefix:(string * string) list -> actions:Framework_db.Schema.action list -> t
val name : t -> string
val checksum : t -> string
val through : t -> string
val prefix : t -> (string * string) list
val actions : t -> Framework_db.Schema.action list
val matches : t -> Migration.manifest -> bool

type catalog

(** Register up to 64 uniquely named snapshots. Discovery uses name order. *)
val catalog : t list -> catalog
val registered : catalog -> t list
val find : catalog -> name:string -> t option
