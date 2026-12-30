(** The run engine of the process runner (outbound-02; spec 3 and 4, N3, N5, N7
    and N9, Amendments 4 and 5). Only this module starts the guard with [--run],
    and only the guard starts a program.

    {b States of a run.}
    + {e Admission}, nothing has been started: the declaration is the registered
      one ([Program_unknown]); the runner is open, the program enabled and its
      files unchanged ([Program_disabled]); the scope admits it
      ([Grant_required], [Grant_refused]); the values and the input are admitted
      ([Argument_refused], [Input_too_large]); a slot of the program and one of
      the process are free ([Overloaded], at once: nobody queues).
    + {e Guard}: the guard's copy is started and has 5 s for its ready byte
      ([Guard_broken]). It has no program yet, so a cancellation or the end of
      the runner just kills it.
    + {e Start}: the runner, the files and the scope are checked once more. Then
      the run counts as started, and the first byte of the frame is written in
      the same step, before any other fiber runs. Every error up to here means
      that nothing ran.
    + {e Exchange}: the frame, the input and both outputs at the same time. The
      first of these asks the guard to stop: no progress on input or output for
      [idle_ms]; [total_ms]; the first byte over an output limit; the caller's
      cancellation; the end of the runner. The rest of the frame is written
      first, then the stop byte. The input is never closed early by a stop, so a
      program cannot take a cut input for a whole one while the guard lives.
    + {e End}: the guard's record and its exit status. The outputs then have
      0.5 s, and one last look without waiting, to come to their end.
    + {e Release}: a guard that is still there is killed and reaped, the slots
      are given back, the observer is told.

    {b What decides.} The record: a program that ended by itself before the
    guard stopped it is judged by its exit status, whatever the application
    asked for meanwhile. So a cleanup that takes its time in silence is never
    [Timeout Idle]. Without exactly one valid record that says that the cleanup
    is complete, a guard that exits 0 and an end of both outputs, the result is
    [Cleanup_unconfirmed], before every other cause: the program is then
    disabled until the next start and its slot is not given back, because
    something may still be running. Of those slots at most one for each program
    counts against the cap of the process.

    {b Bounds.} Ready byte 5 s; the whole frame 5 s; after a stop 7 s, more than
    the guard's own limits add up to; between the end of the guard's report and
    its exit 1 s; the outputs 0.5 s. When one passes, the guard is killed. The
    program itself is bounded by [idle_ms] and [total_ms]. Two waits have no
    bound, because only the kernel can end them: the system call that starts the
    guard, which holds the domain, and the reaping of a guard after SIGKILL.
    [run] waits for both, and so do its slots, a cancelled caller and
    [with_runner].

    {b A held domain.} As much of the frame as the pipe takes is written in the
    step that starts the run. A bound for the guard and the idle limit first let
    Eio look at the descriptors and the other fibers take what has arrived,
    however many timers of the application fell due meanwhile. That is bounded:
    20 looks of at most 0.1 s each, and whatever holds the domain in that time.
    The idle limit can need them twice, when the looks after it only show that
    the last progress was later than the engine knew. Input counts as progress
    only when the pipe is reported as writable and takes some; what the program
    then reads from the pipe is not seen. The total limit is strict: only a
    program that had ended by itself is still judged by its record.

    {b Starved descriptors.} Eio serves due timers before descriptors, so an
    application that always has one due keeps Eio from every descriptor. The
    decisions above and the stop byte need only the clock, so they are on time
    all the same, with both of Eio's backends (Amendment 9). The answer can need
    more. With io_uring a cancelled wait for a descriptor ends only when Eio
    comes to its descriptors again: [run] then returns, the slots are given back
    and a guard that has to be killed is killed only after the starvation,
    however long it lasts. The guard's own deadline does not depend on Eio. When
    a bound passes because the guard's answer could not be seen, the result is
    [Cleanup_unconfirmed], as for any answer that is missing. *)

type cleanup =
  | Tree_clean   (** Linux: every process that the program started has ended *)
  | Group_clean  (** macOS: the program's process group has ended; a process that left it may live on *)

type result = { exit_status : int; stdout : string; stderr : string; duration_ms : int; cleanup : cleanup }

(** What the observer is told: the program's name, a fixed [outcome] code and
    the cleanup. [outcome] is ["ok"], a code of [Error.code], or ["cancelled"]
    for a [Read_only] program that was stopped because its caller was cancelled.
    [None]: the cleanup is not confirmed. *)
type run_end = { program : string; outcome : string; cleanup : cleanup option }

type t

(** The limits of the declaration, which a double lets pass by name. *)
type limit = Idle_limit | Total_limit

(** What one run uses from outside the engine (outbound-03): the environment,
    with its clocks and its process manager; [limiting], which gets the clock of
    [env] and gives the one on which the run waits for that limit, so that the wait
    itself says what it is for; and [starting], which is told the
    declaration and the admitted invocation of each run. It is told after the
    last check of the admission, immediately before the guard is started, in
    the domain of the run: a run that is refused earlier tells nothing. It must
    not raise or wait. If it raises all the same, whatever the exception, no guard
    is started, the slots are given back and the run is [Guard_broken]: a fault of
    a double then looks like that of a guard. [limiting] is called in a fiber of
    the run, after the guard has started, and must not raise or wait either. If it
    raises all the same, the run is [Cleanup_unconfirmed], so the program is
    disabled and its slot stays taken; but after an [Eio.Io] or a
    [Unix.Unix_error] the run goes on without that limit. [refused] is told the error
    when the guard is ready and the check just before the start refuses the run, in
    the domain of the run. A refusal at admission is not told, nor a run that was
    asked to stop. It must not raise or wait. If it raises all the same, the run is
    [Guard_broken]. *)
type world = {
  env : Eio_unix.Stdenv.base; limiting : limit -> Eio.Time.Mono.ty Eio.Std.r -> Eio.Time.Mono.ty Eio.Std.r;
  starting : Program.declaration -> Program.Recorded.t -> unit; refused : Error.t -> unit }

(** [with_runner env ~environment ~registry ~installation ?on_end use] is [use]
    with an open runner. When [use] returns or raises, runs that other fibers
    still have are asked to stop and waited for, so that the caller can close
    the [installation]: no run then holds one of its descriptors.

    [on_end] is called once for each run that started, also when its caller was
    cancelled: after the cleanup, before [run] returns or raises, in the calling
    fiber and protected from cancellation. It must not block. An exception from
    it is counted and dropped.

    [world] and [process_slots] are for test doubles only. [world] is asked once
    in each run of a registered program, in its domain; the run then uses
    nothing of [env]. An exception that it raises leaves [run] before anything is
    taken. By default every run uses [env], a [limiting] that gives back the
    clock that it gets, and a [starting] and a [refused] that do nothing. [process_slots] counts
    for the cap of the process, by default in the one counter that every runner
    shares ([process_slots_held]). *)
val with_runner : Eio_unix.Stdenv.base -> environment:Framework_core.Configuration.environment ->
  registry:Registry.t -> installation:Installation.t -> ?on_end:(run_end -> unit) ->
  ?world:(unit -> world) -> ?process_slots:int Atomic.t -> (t -> 'a) -> 'a

(** One run. A cancelled caller gets Eio's cancellation exception, after the
    cleanup; what became of the program is then only in the observer's record.
    A run that the end of the runner stops is [Program_disabled Guard_refused]
    before the start and [Outcome_unknown] after it, whatever the effect. *)
val run : t -> Scope.t -> Program.invocation -> (result, Error.t) Stdlib.result

val environment : t -> Framework_core.Configuration.environment
val installation : t -> Installation.t

(** The runs that have not ended yet. *)
val running : t -> int

(** How many times [on_end] raised. *)
val observer_failures : t -> int

(** Slots that are taken, also those that are not given back: of the program,
    and of the whole process (every runner without its own [process_slots]). *)
val slots_held : t -> string -> int

val process_slots_held : unit -> int
