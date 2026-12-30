(** Restricted custody checks of operator-supplied files and directories.
    Ordinary application code cannot name this module (policy root
    [Framework_custody]); only reviewed startup libraries use it.

    A path that cannot be examined raises [Unix.Unix_error]; the messages of
    those exceptions hold the path, so a caller must not report them. *)

(** A file or its content does not meet the checks. It carries no detail. *)
exception Refused

(** [absolute path] is a lexical check: canonical and absolute, no empty, [.]
    or [..] segment, no control or space characters, at most 1,024 bytes. *)
val absolute : string -> bool

(** [trusted_directories path] is true when [path] and every ancestor is a
    real directory owned by root or the effective user and not group- or
    world-writable (a root-owned sticky directory is allowed). A symlink is
    refused. *)
val trusted_directories : string -> bool

(** [private_directory path] is true for a real directory owned by the
    effective user, without group or other permissions, whose ancestors are
    trusted. *)
val private_directory : string -> bool

(** [operator_file ~limit ~owners stats]: a regular file with one link, owned
    by one of [owners], not group- or world-writable, at most [limit] bytes. *)
val operator_file : limit:int -> owners:int list -> Unix.stats -> bool

(** [executable_file ~limit stats]: a regular file owned by root or the
    effective user, not group- or world-writable, executable by its owner, not
    empty and at most [limit] bytes. The link count and the setuid and setgid
    bits are not checked: it is for a helper that only runs as a copy, made by
    [copy_verified] with a mode of its own. *)
val executable_file : limit:int -> Unix.stats -> bool

(** [program_file ~limit stats]: an [executable_file] that may run in place: it
    has one link and is neither setuid nor setgid. *)
val program_file : limit:int -> Unix.stats -> bool

(** [opened ~admissible path f] calls [f fd stats] on the file at [path], open
    for reading, and closes it afterwards. [path] must be [absolute] with
    trusted ancestors; [admissible] is applied to its [lstat] and again to the
    opened descriptor, which must have the same device, inode and size.
    Otherwise [Refused] is raised. [stats] are the very ones of the descriptor
    that [admissible] accepted, so a caller that keeps them as the file's
    identity keeps a judged one. *)
val opened : admissible:(Unix.stats -> bool) -> string -> (Unix.file_descr -> Unix.stats -> 'a) -> 'a

(** [read_operator_file ~limit ~owners path] is the content of an [opened]
    [operator_file]. A file whose length changes while it is read is
    [Refused]. *)
val read_operator_file : limit:int -> owners:int list -> string -> string

(** Lowercase hexadecimal SHA-256. *)
val sha256 : string -> string

(** [sha256_opened fd size] is the SHA-256 of the rest of [fd], which must be
    [size] bytes; otherwise [Refused]. *)
val sha256_opened : Unix.file_descr -> int -> string

(** [copy_verified ~admissible source target ~expected_sha256] copies an [opened]
    file to [target], which must not exist, while hashing the
    bytes written. Only a copy with the expected digest is made executable
    (mode 0500). [admissible] is an [executable_file], or stricter; after [Refused] or an I/O failure a partial [target] of mode
    0600 may remain, and the caller removes it. *)
val copy_verified : admissible:(Unix.stats -> bool) -> string -> string -> expected_sha256:string -> unit

(** The private directory of a snapshot, and the executable in it. *)

(** Something of a snapshot could not be removed. *)
exception Cleanup_failed

(** [snapshot ~admissible ~work_directory ~prefix ~name source ~expected_sha256]
    makes a new directory of mode 0700, named from [prefix], in the
    [private_directory] [work_directory], and [copy_verified] to [name] in it.
    [None] when anything is refused or fails: then nothing is left, or
    [Cleanup_failed] is raised. *)
val snapshot : admissible:(Unix.stats -> bool) -> work_directory:string -> prefix:string -> name:string -> string ->
  expected_sha256:string -> (string * string) option

(** Removes the executable, which may be missing, and the directory, which must
    then be empty; otherwise [Cleanup_failed]. *)
val remove_snapshot : string * string -> unit

(** [released ~release run] is [run ()] with [release] called once when it
    returns or raises. [Cleanup_failed] from [release] is raised after a normal
    return; if [run] raised, its exception wins. *)
val released : release:(unit -> unit) -> (unit -> 'a) -> 'a

(** [manifest ~header ~fields ~max_lines text] is the values of each line of an
    operator's list, or [None]. The text is [header] and at most [max_lines]
    lines, each ended by a newline and nothing else. A line is [field=value]
    for each of [fields], in that order, with one space between them. The first
    values are not empty and strictly ascending by bytes, so none repeats.
    There are no comments or empty lines. The caller checks the values. *)
val manifest : header:string -> fields:string list -> max_lines:int -> string -> string list list option
