(** What discovery ([inspect], [capabilities]) prints of a compiled program
    (outbound-02 Task 6; spec 5). It is made from the declaration alone.

    A declared constant can name a path, so no text of one is printed: a literal
    is only marked, a choice is the number of its values, and an environment
    entry is its name. *)

(** Each program's name and entry, in name order. *)
val registry : Registry.t -> (string * Yojson.Basic.t) list
