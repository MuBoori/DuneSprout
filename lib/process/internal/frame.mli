(** The one message that the application sends to the guard (outbound-02). The
    format is in the header of [guard.c], which checks every range again. *)

(** [encode launch declaration argv]: the program's path, limits, total
    deadline, [argv] and declared environment. The address space limit is sent
    only where the guard can set it (Linux). *)
val encode : Installation.launch -> Program.declaration -> string list -> string

(** What ends a run when it is sent after a whole frame. Inside a frame it would
    end the guard without a record, and in place of the rest of one it can never
    complete it. *)
val stop : string
