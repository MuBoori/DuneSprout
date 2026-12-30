(** The one line that the guard writes about a run (outbound-02; the format is
    in the header of [guard.c]). *)

type finish = Exited of int | Signaled of int

type ending =
  | Ended     (** the program ended by itself; an end counts even when a stop was on its way *)
  | Stopped   (** the application asked for it *)
  | Deadline  (** the guard's own copy of the total deadline *)

type t =
  | Not_executed  (** the program never ran *)
  | Ran of { finish : finish; children : bool; ending : ending }

(** The greatest length of a record. *)
val limit : int

(** [parse containment text] is the record when [text], all that the guard wrote
    after its ready byte, is exactly one record that says that this system's
    cleanup is complete. Anything else is [None], also a well-formed record with
    [unconfirmed]: then nothing is known about the run. *)
val parse : Installation.containment -> string -> t option
