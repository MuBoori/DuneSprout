(** What the startup verified and the runner starts: the guard's private copy,
    the shared working directory and an open descriptor of each checked program
    (outbound-02 Task 4; spec 2.3, N6, N7). Nothing here starts a process, and
    no path in it may reach a caller, an error or a log. *)

(** What the guard proves after a run on this system: that the program's whole
    tree ended (Linux), or only its process group (macOS). *)
type containment = Tree | Group

(** A checked program file. *)
type program

(** [program ~path ~descriptor stats]: [stats] are those of [descriptor] from
    before its content was read, and judged by the file rules. The installation
    closes [descriptor]. *)
val program : path:string -> descriptor:Unix.file_descr -> Unix.stats -> program

(** Closes the descriptor of a program that no installation gets. *)
val discard : program -> unit

(** The guard's private copy, as it was made. *)
type guard

(** [guard path]: a regular file of the effective user, with mode exactly 0500
    and one link. [None] also when the system refuses to look. *)
val guard : string -> guard option

(** The checked working directory. *)
type directory

(** [directory path]: a real directory of the effective user, with mode exactly
    0500, and empty ([only_dots]). [None] also when the system refuses to look. *)
val directory : string -> directory option

(** The system could not look. That is no difference (Amendment 7). *)
exception Not_looked

(** [only_dots next]: whether a listing, of which [next] gives the entries as
    [Unix.readdir] does, has only ["."] and [".."]. [Unix.readdir] also ends with
    [End_of_file] when the system call fails, so an end before both were seen is
    [Not_looked]. *)
val only_dots : (unit -> string) -> bool

type t

(** Every program is disabled with the reason. *)
val refused : Error.disabled_reason -> string list -> t

val make : guard:guard -> directory -> containment -> (string * (program, Error.disabled_reason) result) list -> t

(** All that one run needs. [path] is only for the guard's comparison on macOS;
    on Linux [descriptor] itself is executed. *)
type launch = { guard : string; working_directory : string; containment : containment; path : string;
                base_name : string; descriptor : Unix.file_descr }

(** [admit t name] checks again, just before a run. The working directory must
    still be the same one, with its owner and mode, and empty, and the guard's
    copy the file that was made: otherwise every program is disabled
    ([Guard_refused]). A declared program runs as the same user and could
    replace the copy; this finds it, but is no sandbox. The descriptor and the path must
    still have the device, inode, size, link count, modification time and change
    time of the checked file: otherwise the program is disabled ([Changed]). A
    disabled program stays so until the next start: its error is
    [Program_disabled].

    A check that the system refuses, for example because the process has no free
    descriptor, found no difference: the answer is [Guard_broken] and nothing is
    disabled (Amendment 7). No system error leaves this function. *)
val admit : t -> string -> (launch, Error.t) result

(** [disable t name reason] disables one program. The first reason stays. *)
val disable : t -> string -> Error.disabled_reason -> unit

(** In the given order. *)
val states : t -> (string * Error.disabled_reason option) list

(** [None] when no program could be enabled. *)
val containment : t -> containment option

(** Disables every program ([Guard_refused]) and then closes the descriptors.
    No run may still hold a [launch]: its number could then name another file. *)
val close : t -> unit
