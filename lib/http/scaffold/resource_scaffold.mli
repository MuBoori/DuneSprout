(** Reviewed, offline source scaffolding for explicit JSON:API projections. *)
type t

val plan : name:string -> resource_type:string -> fields:string list -> (t, unit) result
val name : t -> string
val type_name : t -> string
val field_names : t -> string list
val path : t -> string
val source : t -> string
val next_actions : string list
val write : cwd:_ Eio.Path.t -> t -> (unit, unit) result
