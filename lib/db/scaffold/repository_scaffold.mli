(** Offline source for a reviewed, shared-table PostgreSQL repository. *)
type t

(** Repository names start with a lowercase ASCII letter and contain up to
    48 snake-case ASCII characters. Table and column names are PostgreSQL
    identifiers. [id] is reserved for the positive bigint identity key. *)
val plan : name:string -> table:string -> text_column:string -> (t, unit) result
val name : t -> string
val table : t -> string
val text_column : t -> string
val path : t -> string
val source : t -> string
val next_actions : string list

(** Exclusively create one source file in the fixed [app/repositories]
    directory. It may create its two directories. It cannot register the
    source, change database grants, or use a database. Inspect a retained
    partial file before retrying a failed write. *)
val write : cwd:_ Eio.Path.t -> t -> (unit, unit) result
