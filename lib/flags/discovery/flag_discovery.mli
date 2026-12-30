(** Offline projection of the explicitly registered, validated declarations.
    Pass the returned version into job projection so its vocabulary matches
    the final manifest. This operation needs no reader, operator or store. *)
val inspect : baseline:int -> Flag_bootstrap.catalog -> int * (string * Yojson.Basic.t) list
