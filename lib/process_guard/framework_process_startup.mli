(** Restricted startup of the process runner (outbound-02 Task 4; spec 2.3, 2.4,
    N4, N6, N7). Ordinary application code cannot name this module (policy root
    [Framework_process_startup]); the production entry point is
    [Framework_process_bootstrap], and tests use [Framework_process_testing].

    [with_started] runs once per process start and starts no declared program:
    + in production, a root user is refused ([Guard_refused]);
    + the installed guard is copied into a private 0700 directory, only when its
      SHA-256 is the expected one, and an empty working directory of mode 0500
      is made beside the copy;
    + the copy runs [--probe] once, with 10 s to answer. Only exit status 0
      with this system's exact clean line is a success. After any other answer,
      or none in time, nothing more is tried;
    + the operator's program file is read once, and each program in it is
      checked and kept open.

    What fails before the last step disables every program, and what fails in it
    only the program concerned.

    {b Files that have just changed.} On Linux change times move in steps of
    milliseconds, so a second write in the same step shows in no field. The
    installed guard and each program file are therefore trusted only when their
    change time is at least 1 s older than the start of their check. For a
    younger one startup waits, about 1 s at most for all files together, and
    then checks it from the beginning. One that is still too young, for example
    with a change time in the future, is refused: the guard with
    [Guard_refused], a program with [Changed]. A later ordinary write on a local
    file system then gets another change time.

    {b What the change check does not find} (Amendment 6). The content is hashed
    once, here; before a run only identity and times are compared. These need not
    show a write through a memory mapping that was opened before the check, a
    write after the clock was turned back, or one on a network file system whose
    server clock is more than 1 s behind. Only someone who may write the file can
    do this, so after startup its owner is trusted: install program files owned
    by root, not by the user that runs the service.

    {b Time.} Startup has no fixed bound: every program file is read and hashed,
    which takes some seconds for each GiB, and 64 files of 256 MiB are allowed.
    Hashing one file holds the calling domain, so other fibers of that domain
    stand still. Between two files they run, and a cancelled startup stops
    there. *)

type settings
type error = Invalid_settings

(** [settings] checks its arguments lexically: three canonical absolute paths
    ([Framework_custody.absolute]). [with_started] checks the files. *)
val settings : guard:string -> work_directory:string -> program_file:string -> (settings, error) result

(** [settings_of_environment ~read] reads [FRAMEWORK_PROCESS_GUARD],
    [FRAMEWORK_PROCESS_WORK_DIRECTORY] and [FRAMEWORK_PROCESS_PROGRAM_FILE]:
    all three ([Some]) or none ([None]); any other combination, or an invalid
    value, is [Invalid_settings]. *)
val settings_of_environment : read:(string -> string option) -> (settings option, error) result

(** [parse_programs text] is the program file as (name, path, SHA-256), or
    [None]. Its first line is [framework.process.programs.v1]. Each further
    line, at most 64, is [program=NAME path=PATH sha256=DIGEST] with ascending
    names, an [absolute] path and 64 lowercase hexadecimal digits
    ([Framework_custody.manifest]). *)
val parse_programs : string -> (string * string * string) list option

(** What the guard's probe answered. *)
type probe =
  | Exited of int * string  (** the exit status and all it wrote *)
  | Failed  (** not started, ended by a signal, or more output than any answer *)
  | Late

(** [judge environment probe] is what this system can contain. A clean answer
    that proves only the process group (macOS) is not enough for production
    ([Containment_unavailable]). That is also the reason when the guard says
    that it cannot contain, or could not end, a tree (its exit statuses 13 and
    20); every other answer is [Guard_refused]. *)
val judge : Framework_core.Configuration.environment -> probe ->
  (Framework_process_internal.Installation.containment, Framework_process_internal.Error.disabled_reason) result

(** [refuses_user environment euid]: root in production. A service as root loses
    the protection of the guard's descriptors (N4). *)
val refuses_user : Framework_core.Configuration.environment -> int -> bool

type program_state = {
  name : string;
  state : (Framework_process_internal.Installation.containment,
           Framework_process_internal.Error.disabled_reason) result;
}

(** [state_json states] lists each program in registry order: a ready one as
    [{"name", "cleanup", "address_space_limit"}], with ["tree_clean"] and [true]
    on Linux and ["group_clean"] and [false] on macOS, which refuses that limit;
    a disabled one as [{"name", "disabled": "<fixed reason>"}]. It holds no path
    and no digest. *)
val state_json : program_state list -> Yojson.Basic.t

(** [states] are those at the start. [installation] also holds later ones, and
    every program in it is disabled once [with_started]'s callback has ended. *)
type started = { installation : Framework_process_internal.Installation.t; states : program_state list }

(** Raised by [with_started] when its private directory cannot be removed, for
    example because a program left a file in the working directory: after [run]
    returns (its result is then discarded) or after a refused copy. When [run]
    raises, its own exception is re-raised instead. *)
exception Cleanup_failed

val with_started : Eio_unix.Stdenv.base -> environment:Framework_core.Configuration.environment ->
  expected_sha256:string -> settings option -> Framework_process_internal.Registry.t -> (started -> 'a) -> 'a
