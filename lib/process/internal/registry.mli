(** The registered programs of an application (outbound-02; spec 2.1, N14). *)

(** Opaque to polymorphic operations, like a program. *)
type t
type error = Empty | Too_many | Duplicate_name | Invalid_concurrency | Output_too_large

(** [make ?max_concurrent programs] refuses no program, more than 64, a repeated
    name, a process-wide cap ([max_concurrent], default 16) outside 1 to 64,
    and declarations whose runs at that cap could hold more than 256 MiB of
    standard output and standard error together. *)
val make : ?max_concurrent:int -> Program.packed list -> (t, error) result

(** In bytewise name order. *)
val programs : t -> Program.packed list

val max_concurrent : t -> int

(** Whether this very declaration is registered (physical identity). *)
val registered : t -> Program.declaration -> bool
