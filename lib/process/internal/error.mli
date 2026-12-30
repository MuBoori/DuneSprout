(** The closed process error type (outbound-02). Every value maps to one fixed
    code; no argument, input, output or operator path ever reaches a code. *)

(** Why a program cannot run until the next start. *)
type disabled_reason =
  | Not_configured           (** no settings, or no program-file line for the program *)
  | Program_file_invalid     (** the program file is unreadable, refused by custody or malformed *)
  | Path_refused             (** the executable is missing or refused by its custody checks *)
  | Not_native               (** not an ELF (Linux) or Mach-O (macOS) file *)
  | Name_refused             (** a known shell, interpreter or launcher, or a name that cannot be [argv[0]] *)
  | Digest_mismatch
  | Guard_refused            (** the guard or its working directory was refused *)
  | Containment_unavailable  (** this system cannot contain a program's tree, or not well enough for production *)
  | Changed                  (** the executable changed after startup *)
  | Cleanup_unconfirmed      (** an earlier run may have left a process behind *)

type phase = Idle | Total

type t =
  (* Before the start: nothing ran. *)
  | Program_unknown | Program_disabled of disabled_reason | Overloaded | Argument_refused | Input_too_large
  | Grant_required | Grant_refused
  | Guard_broken   (** the guard failed before the start, or the system refused to check it or the
                       program, for example without a free descriptor; the next run may work *)
  | Start_failed   (** the program could not be executed *)
  (* After the start, with a confirmed cleanup, for a [Read_only] program. *)
  | Exit_refused of int  (** the program ended with this status, which it does not declare *)
  | Signaled | Timeout of phase | Output_too_large
  | Left_children  (** the program ended while a descendant was alive; the descendant was killed *)
  | Outcome_unknown  (** any of those five for an [Effectful] program *)
  | Cleanup_unconfirmed  (** the outcome is unknown and a process may still be running *)

(** The fixed label of a disabled reason, e.g. ["digest_mismatch"]. *)
val disabled_label : disabled_reason -> string

(** The fixed code of an error, e.g. ["program_disabled:changed"] or
    ["timeout:idle"]. The code of [Exit_refused] does not carry the status. *)
val code : t -> string
