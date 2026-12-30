(** Offline plans for a reviewed owner policy. Publication has no database,
    account, policy registration, or routing effects. *)
type t

(** Names start with a lowercase ASCII letter and contain at most 48 ASCII
    lowercase letters, decimal digits, or underscores. *)
val plan : name:string -> (t, unit) result
val name : t -> string
val path : t -> string
val source : t -> string
val next_actions : string list

(** Exclusively create one file in the fixed [app/policies] directory. *)
val write : cwd:_ Eio.Path.t -> t -> (unit, unit) result
