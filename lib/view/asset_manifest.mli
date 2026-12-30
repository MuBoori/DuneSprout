(** Bounded, same-origin Vite manifest resolution. *)

type mode = Development | Production
type error = Invalid_manifest | Missing_entry
type kind = Javascript | Stylesheet | Png
type asset
type entry
type t

(** Resolve Vite manifest JSON. Produced files must be beneath [assets/].
    Production outputs require a Vite-style hash suffix. Plain static files
    can be explicitly listed beneath [static/]. The resulting local URLs
    are all beneath [/build/]. At most 96 files can be admitted. *)
val vite : mode:mode -> ?static:string list -> string -> (t, error) result

(** Declare a static-only catalog without Vite. JS and CSS entries are
    selected using their declared [static/] paths. *)
val static : string list -> (t, error) result

(** Select a declared JS or CSS entry with its transitive static stylesheets.
    Referenced dynamic outputs are included in the resolved file catalog. *)
val entrypoint : t -> name:string -> (entry, error) result

val entry_assets : entry -> asset list
val assets : t -> asset list
val path : asset -> string
val url : asset -> Framework_core.Safe_url.t
val kind : asset -> kind
val media_type : asset -> string
