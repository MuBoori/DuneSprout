(** Static names for validated PostgreSQL configurations. Declare bindings at
    bootstrap and resolve only the binding required by the current operation. *)
type 'role t
type 'role catalog
type resolution_error = Missing | Invalid

(** Declarations require a valid database identifier as their name and a
    portable uppercase environment variable name as their setting.
    Invalid declarations raise [Invalid_argument]. *)
val runtime : name:string -> setting:string -> Postgres.runtime t
val local_runtime : name:string -> setting:string -> user:string -> Postgres.runtime t
val migration : name:string -> setting:string -> Postgres.migration t

val name : 'role t -> string

(** Ordinary setting-reader exceptions are redacted to [Invalid]. Cancellation
    and fatal runtime exceptions propagate, including the original Eio aggregate
    when a nested cause requires shutdown. *)
val resolve : read:(string -> string option) -> 'role t ->
  ('role Postgres.Config.t, resolution_error) result

(** Duplicate names are rejected. Construct separate catalogs for each role
    and authority scope. Discovery returns only names in lexical order. *)
val catalog : 'role t list -> ('role catalog, Error.t) result
val find : 'role catalog -> string -> 'role t option
val names : 'role catalog -> string list
