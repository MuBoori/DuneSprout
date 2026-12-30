(** A test double of the process runner (outbound-03). Ordinary application code
    cannot name this module (policy root [Framework_process_fake]), and no
    production executable links it. Those two controls keep a double out of
    production. The check of [FRAMEWORK_ENV] below only guards against mistakes.

    The application gets the production type of a runner, on the production
    engine: the registry, scopes, admission of values and input, slots, output
    caps, limits and the judgement of a record are the real ones. Only the guard
    of each run is played. Nothing is started.

    So a fault is named by what happens outside, and the engine derives the
    error: [Killed_by 9] is [Signaled] for a [Read_only] program and
    [Outcome_unknown] for an [Effectful] one.

    {b Time.} Each run has a clock of its own that stands still. It moves only when
    a step is silent, and then to the limit that passes. No limit is waited for.
    The wall clock, which only decides whether a grant has expired, is the real
    one. [duration_ms] means nothing.

    {b Limits.} A test can pass here and the run fail in production, because of a
    digest, path or owner that the startup refuses, a program that does not read
    its input or reads its arguments differently, the limits on processor time,
    memory and files, what the system can prove about a cleanup, or real time. No
    result of a double is evidence that a program ran or was cleaned up. *)

type runner = Framework_process_internal.Runner.t

(** {2 Steps} *)

(** What one run of one program gets. Steps of one program are taken in the order
    of the list, and runs at the same time take them in the order in which their
    guards are started, so such a test should give them equal steps. Nothing is
    matched on the arguments or the input: the records say what was asked. Every
    step answers a stop of the engine as the guard does, at any time. *)
type step

(** The program reads its input to the end, writes both outputs and ends by itself
    with [status]. The engine judges the status, and the outputs, which may exceed
    the caps of the declaration. *)
val finish : ?stdout:string -> ?stderr:string -> status:int -> 'f Framework_process_internal.Program.t -> step

type fault =
  | Guard_breaks_before_start  (** nothing ran; the next run may work *)
  | Guard_breaks_after_start
      (** [Cleanup_unconfirmed]. As in production, this disables the program for the
          rest of the scope. *)
  | Start_fails                (** the program could not be executed *)
  | Killed_by of int
      (** the system's number of the signal, 1 to 127, and not OCaml's, as [Sys.sigkill].
          It is not checked that the system would end a program with it: one that is
          ignored or does not exist gives the same. A caller is never told the number. *)
  | Silent_after of string     (** this standard output, then silence *)
  | Drips                      (** output until the total limit *)
  | Leaves_children            (** ends with the first accepted status while a descendant is alive *)

val fail : fault -> 'f Framework_process_internal.Program.t -> step

(** {2 Records} *)

(** One run, noted just before its guard is started: a run that is refused before
    that leaves none. The arguments and the input are the caller's data and may
    hold secrets: printing, comparing or hashing a record shows nothing of them, nor
    does a walk through its fields, and [Marshal] refuses it. Only the accessors
    below return them, and [Marshal] with [Closures] writes them, as it does for the
    engine's own invocations. Do not print what they return. *)
type run

(** The name of the program. *)
val name : run -> string

(** The arguments after the first word. That word is only a placeholder here when
    the declaration has no [argv0], so it is left out. *)
val arguments : run -> string list

val input : run -> string

(** The name of the program, the number of arguments, and sizes. *)
val pp_run : Format.formatter -> run -> unit

(** {2 The scope} *)

type error =
  | Not_test_environment
      (** [FRAMEWORK_ENV] is not [test]; as in the bootstrap, unset is production *)
  | Invalid_script
      (** more than 256 steps; a program, also in [disabled], that is not a
          registered value; an exit status outside 0 to 255; a signal outside 1 to
          127; two different reasons for one program *)
  | Unexpected_call of string  (** the program of the first run that found no step *)
  | Steps_left of string list
      (** the program of each step that no run took, in the order of the steps *)

(** [with_runner env registry steps run] gives [run] a runner and returns what it
    returned with the runs in the order in which their guards were started. The
    first two errors come before [run] is called, and the others when it has
    returned, [Unexpected_call] first. Its result is not returned with an error.

    - A run without a step is answered as a guard that broke before the start
      ([Guard_broken]), and noted.
    - An exception or a cancellation of [run] leaves unchanged. It can be the
      consequence of an unexpected call: a test that fails on [Guard_broken] should
      look for one.
    - [disabled] programs are so from the start, for that reason.
    - [on_end] is the observer of the real runner. As there, an exception from it
      is dropped, changes no result and is only counted
      ([Framework_process.observer_failures]). So do not assert in it: note what
      it is told, and assert afterwards.
    - However [run] ends, the runner is closed: a later run is
      [Program_disabled Guard_refused], and one that still runs in another fiber is
      stopped and waited for. A silent step does not keep the scope open.
    - The runner can be used from several domains, like a real one. Its runs count
      for a cap of its own and never for that of the process.
    - The cleanup of a result is that of the system: [Tree_clean] on Linux and
      [Group_clean] on macOS.
    - The engine checks real files. So the double makes a directory of mode 0700
      among the system's temporary files, with an empty file for the guard, an empty
      working directory and an empty file for each program that is not disabled. It
      removes them when [run] returns, raises or is cancelled, but only what is still
      as it made it: it follows no symbolic link and leaves everything else where it
      is. [exit] inside [run] and a signal that ends the process leave them behind.
      The check and the removal are two system calls: what another program of the
      user puts there between them is removed. Of the outer directory, whose times
      change, only the device, number, kind, owner and mode are compared, and it is
      removed only if something in it was still the double's and has been removed. So
      it also stays, empty, when [run] removed everything in it. A file or working
      directory with the same number is told from the double's by its times, as finely
      as the file system keeps them.
    - An exception inside the double itself leaves [with_runner]. When the files
      cannot be made, that is before [run] is called, and what was made is removed.
      Otherwise it is when [run] has returned, also when [run] only saw an error of
      the runner: the first of the start of a guard, of a step, of the engine's second
      look at its files just before the program would start, when that look is not
      possible, or of the removal. A removal that found something changed or cannot remove it is such an
      exception. If [run] itself raises, for example because it asserts on that
      error, its exception leaves and the fault of the double is not shown.
    - The usual cause of such a fault is that no descriptor is left. The scope holds
      one for each program that is not disabled, and a run needs up to 17 at the same
      time: 11 that the engine holds itself, and 6 for the double. (A real run needs
      14, or 15 with io_uring, because starting a process takes some for a moment.)
      When the engine has too few before it starts a guard, the run is
      [Guard_broken], as a real one. That is noted nowhere: the run leaves no record,
      and its step is left for a later run. So a scope whose [run] tries again, or
      whose script has no step for it, can still end [Ok]. *)
val with_runner : Eio_unix.Stdenv.base ->
  ?disabled:(Framework_process_internal.Program.packed * Framework_process_internal.Error.disabled_reason) list ->
  ?on_end:(Framework_process_internal.Runner.run_end -> unit) ->
  Framework_process_internal.Registry.t -> step list -> (runner -> 'a) -> ('a * run list, error) result
