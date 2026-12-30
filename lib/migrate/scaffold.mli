(** Editable migration source. Planning is pure and never changes the manifest. *)
type t

val plan : name:string -> version:string -> (t, unit) result
val version_at : float -> string
val version : t -> string
val path : t -> string
val source : t -> string
val next_actions : string list

(** Create the planned file exclusively beneath the supplied workspace.
    Filesystem failure returns an error. Inspect a retained partial file before retrying. *)
val write : cwd:_ Eio.Path.t -> t -> (unit, unit) result
