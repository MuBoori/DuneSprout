(** Offline plans for a standalone pure OCaml view extension. *)
type t
type publication_error = Unsafe_parent | Exists | Interrupted | Unavailable

val plan : name:string -> (t, unit) result
val name : t -> string
val package : t -> string
val module_name : t -> string
val version : t -> string
val files : t -> (string * string) list

(** Reserve the package directory in the current owned workspace. A failed
    publication may leave a partial tree. Existing paths are never replaced. *)
val publish : t -> (unit, publication_error) result
