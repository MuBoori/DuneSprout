(** Declared programs with typed arguments (outbound-02, partial). A program is
    compiled in, registered explicitly and given its executable by the operator.
    There is no command string, no shell and no argv list. A run works in
    development and test. In production only a reviewed command that consumed an
    [external] operator grant has a scope that admits one; with the scope that
    ordinary code has, every run there is [Error.Grant_required].

    The submodules are explicit signatures over the restricted
    [Framework_process_internal] types, not module aliases: ordinary code names
    only [Framework_process]. *)

(** A declaration together with its argument values and input. Its values are
    admitted when it is run, so a refused one is [Error.Argument_refused], not
    an exception (see [Args.choice] for the one condition).

    Ordinary code cannot read an invocation back. An invocation, a [Program.t]
    and a [Registry.t] are opaque to polymorphic operations: [=] and
    [Hashtbl.hash] follow the identity, never the content, and the order of
    [compare] has no meaning. What stops serialization with closures is the
    policy checker, which refuses [Marshal]. *)
type invocation = Framework_process_internal.Program.invocation

(** Argument templates. A template's type is the function of its values: with
    {[ Args.(option "--width" (int ~min:1 ~max:4096) @@ flag "--strip" @@ empty) ]}
    a caller supplies an [int] and a [bool]. An invalid template is refused by
    [Program.declare] ([Invalid_arguments]). A template can be compared and
    hashed: it holds only declared constants and must not hold a secret. *)
module Args : sig
  (** [Word]: ASCII letters, digits, [_], [-] and [.], not starting with [.].
      [Line]: valid UTF-8 without [/ \ @ = : ~ |] and the dot and slash
      look-alikes that the outbound paths refuse, not starting with [.] or [+].
      It allows other punctuation, such as [% , ; * [ ] { }]: review whether
      the program gives it a meaning.
      [Unrestricted_line]: valid UTF-8; the value may name a file or a URL, so
      review the program's grammar before declaring one.

      Each refuses an empty value, C0 and C1 control characters, DEL, U+2028,
      U+2029, bidirectional controls, U+200B, U+2060 to U+2064, U+FEFF, tag
      characters and noncharacters. The joiners U+200C and U+200D are allowed. *)
  type text_class = Framework_process_internal.Args.text_class = Word | Line | Unrestricted_line

  type 'a value = 'a Framework_process_internal.Args.value

  (** An integer from [min] to [max]. *)
  val int : min:int -> max:int -> int value

  (** One of the listed values, written as its text. The values must be distinct,
      plain and acyclic, best constant constructors. Functions are refused, but
      a cyclic value is not detected: comparing one can exhaust the memory or
      never end, here and in [invoke]. *)
  val choice : ('a * string) list -> 'a value

  (** Text of a class, of 1 to [max_bytes] bytes ([max_bytes] at most 64 KiB). *)
  val text : text_class -> max_bytes:int -> string value

  type ('f, 'r) t = ('f, 'r) Framework_process_internal.Args.t
  val empty : ('r, 'r) t

  (** A constant element. [--] is written with [terminator]. *)
  val literal : string -> ('f, 'r) t -> ('f, 'r) t

  (** The name, or nothing. Option names are [-x] or [--name]. *)
  val flag : string -> ('f, 'r) t -> (bool -> 'f, 'r) t

  (** One element, [--name=value]. Only [--name] options have this form. *)
  val option : string -> 'a value -> ('f, 'r) t -> ('a -> 'f, 'r) t

  (** Two elements, the name and a value that does not start with [-]. *)
  val option_pair : string -> 'a value -> ('f, 'r) t -> ('a -> 'f, 'r) t

  (** One element. It may start with [-] only after [terminator]. *)
  val positional : 'a value -> ('f, 'r) t -> ('a -> 'f, 'r) t

  (** The element [--]. No flag, option or second terminator may follow it.
      A value that is only [-] is refused everywhere; only a [literal] may be [-].

      Do not put a constant option that takes a value directly before it: with
      [literal "-o" @@ terminator @@ positional v] a program may read [--] as
      the value of [-o], and then [v] as an option. This is not detected. *)
  val terminator : ('f, 'r) t -> ('f, 'r) t
end

module Program : sig
  (** A declared program whose values form the function ['f]. *)
  type 'f t = 'f Framework_process_internal.Program.t

  type effect_kind = Framework_process_internal.Program.effect_kind = Read_only | Effectful

  (** Sizes in bytes: input and standard output up to 16 MiB, standard error up
      to 64 KiB, [file_bytes] (largest written file) up to 1 GiB,
      [address_space] whole MiB from 64 MiB to 8 GiB (Linux only); [cpu_seconds] 1 to 300,
      [open_files] 8 to 256. *)
  type limits = Framework_process_internal.Program.limits = {
    max_stdin : int; max_stdout : int; max_stderr : int; cpu_seconds : int; file_bytes : int; open_files : int;
    address_space : int }

  (** Each from 50 ms to 10 minutes. *)
  type timeouts = Framework_process_internal.Program.timeouts = { idle_ms : int; total_ms : int }

  type declaration_error = Framework_process_internal.Program.declaration_error =
    | Invalid_name | Invalid_arguments | Invalid_environment | Invalid_exits | Invalid_limits | Invalid_timeouts
    | Invalid_concurrency

  (** [name]: 1 to 63 of [a-z], [0-9] and [-], starting with a letter and not
      ending in [-]. [argv0]: by default the base name of the program's file. A
      declared one is a base name of printable ASCII without [/], spaces or a
      leading [-], and not the name of a known shell, interpreter or launcher,
      nor one that continues such a name with a digit, [.], [-] or [_].
      An invalid one, and constants that alone exceed the argv caps of 64
      elements and 64 KiB, are [Invalid_arguments]. [environment]: the whole environment,
      constants only, at most 32 entries and 16 KiB, and no name starting with
      [LD_] or [DYLD_]; secrets go through standard input. [accepted_exits]:
      by default 0 only. [max_concurrent]: 1 to 16. *)
  val declare : name:string -> args:('f, invocation) Args.t -> ?argv0:string ->
    ?environment:(string * string) list -> ?accepted_exits:int list -> effect_kind:effect_kind -> limits:limits ->
    timeouts:timeouts -> max_concurrent:int -> unit -> ('f t, declaration_error) result

  type packed = Framework_process_internal.Program.packed = Program : 'f t -> packed
end

(** [invoke ?stdin program] is the function of the program's argument values,
    ending in an [invocation]: [invoke ~stdin thumbnail 640 true]. An unfinished
    call is a function: comparing it raises, and its hash tells nothing about
    the input or the values given so far. *)
val invoke : ?stdin:string -> 'f Program.t -> 'f

module Registry : sig
  type t = Framework_process_internal.Registry.t
  type error = Framework_process_internal.Registry.error =
    | Empty | Too_many | Duplicate_name | Invalid_concurrency | Output_too_large

  (** At most 64 programs with distinct names. [max_concurrent] is the cap of
      concurrent runs in the process, 1 to 64, by default 16. The largest
      declared outputs of that many runs may be 256 MiB together. Only the
      declarations given here are registered: another one with the same name is
      [Error.Program_unknown]. *)
  val make : ?max_concurrent:int -> Program.packed list -> (t, error) result

  (** What discovery prints of each program, in name order: name, effect,
      argument shape, limits and timeouts. A declared constant can name a path,
      so its text is left out: that of a literal, of a choice and of an
      environment entry, of which only the name is shown. *)
  val manifest : t -> (string * Yojson.Basic.t) list
end

(** The closed error type. Every value has one fixed code; no argument, input,
    output or operator path reaches it.

    Up to [Start_failed] nothing ran. [Exit_refused], [Signaled], [Timeout],
    [Output_too_large] and [Left_children] follow a confirmed cleanup of a
    [Read_only] program; for an [Effectful] one they are [Outcome_unknown].
    A run that the end of the runner stopped is [Outcome_unknown] for both.
    [Cleanup_unconfirmed] means that the outcome is unknown and that a process
    may still be running. *)
module Error : sig
  type disabled_reason = Framework_process_internal.Error.disabled_reason =
    | Not_configured | Program_file_invalid | Path_refused | Not_native | Name_refused | Digest_mismatch
    | Guard_refused | Containment_unavailable | Changed | Cleanup_unconfirmed
  type phase = Framework_process_internal.Error.phase = Idle | Total
  type t = Framework_process_internal.Error.t =
    | Program_unknown | Program_disabled of disabled_reason | Overloaded | Argument_refused | Input_too_large
    | Grant_required | Grant_refused | Guard_broken | Start_failed | Exit_refused of int | Signaled
    | Timeout of phase | Output_too_large | Left_children | Outcome_unknown | Cleanup_unconfirmed
  val disabled_label : disabled_reason -> string
  val code : t -> string
end

(** Run scopes. Ordinary code has only [ambient], which admits every program in
    development and test and is [Error.Grant_required] in production. *)
module Scope : sig
  type t = Framework_process_internal.Scope.t
  val ambient : t
end

(** What was proved after a run: that every process the program started has
    ended (Linux), or only the program's process group (macOS, a development
    platform here: a process that left the group may live on). *)
type cleanup = Framework_process_internal.Runner.cleanup = Tree_clean | Group_clean

(** A completed run: the program ended by itself with an accepted status and
    left nothing behind. Both outputs are untrusted data. The duration contains
    the cleanup. *)
type result = Framework_process_internal.Runner.result = {
  exit_status : int; stdout : string; stderr : string; duration_ms : int; cleanup : cleanup }

(** What the runner's observer gets for each run that started: the program's
    name, a fixed code (["ok"], a code of [Error.code], or ["cancelled"] for a
    [Read_only] program whose caller was cancelled), and the cleanup, [None]
    when it is not confirmed. *)
type run_end = Framework_process_internal.Runner.run_end = {
  program : string; outcome : string; cleanup : cleanup option }

(** The started service, made only by the restricted bootstrap, which checks the
    guard and the operator's program files. *)
type runner = Framework_process_internal.Runner.t

(** [run runner scope invocation] runs one registered program and waits for its
    end and for the end of what it started (the engine's contract is in
    [Framework_process_internal.Runner]). There is no queue and no retry.

    [idle_ms] is the longest time without a byte read from either output or
    taken by the pipe of the input. The engine does not see the program read: one
    that reads slowly shows progress only when the pipe takes another 4 KiB, and
    none once the rest of the input is in the pipe (up to 64 KiB). What the
    program did while something held the domain counts for [idle_ms]; [total_ms]
    counts from the start and is strict.

    A run may wait 5 s for its guard before it starts, and the answer can come
    later than the limits. Normally it follows the program's end and its cleanup,
    which has at most 5 s. A guard that is stopped or hangs tells nobody of the
    program's end: the answer then comes after [idle_ms] or [total_ms], up to 7 s
    in which the guard is waited for, and up to 0.5 s for the outputs.

    When the application's own timers or a held domain keep Eio from looking at
    its descriptors, the 5 s before the start and the 7 s can each take up to 2 s more, and
    [idle_ms] up to 4 s: before one of them counts, the engine looks up to 20
    times, for at most 0.1 s each, at what has arrived meanwhile, and for
    [idle_ms] once more when it finds that the last progress was later than it
    knew. Time in which something holds the domain comes on top. Otherwise these
    looks take no noticeable time.

    These are the times at which the engine decides and asks the guard to stop
    the program. With Eio's io_uring backend the {e answer} has no such bound
    while timers of the application are due all the time: it, the slots and the
    killing of a guard that hangs then wait until Eio comes to its descriptors
    again. The guard still ends the program on time. When the guard's answer
    cannot be seen for so long that a bound and its looks pass, the run is
    [Cleanup_unconfirmed]: the 7 s after a stop, or, also without a stop, the 1 s
    between the end of the guard's report and its exit.

    Two waits have no bound of their own, because only the kernel can end them,
    and they come on top of these times: the system call that starts the guard,
    during which the calling domain stands still, and the reaping of a guard
    that had to be killed, for example while it is in uninterruptible sleep. A
    run never answers before its guard is reaped, and until then it keeps its
    slots, a cancelled caller, and the end of the runner waiting.

    When the system refuses a check or a start, for example because the process
    has no free descriptor, that run is [Guard_broken] and the next one may work.
    A run that is stopped because its runner ends is [Outcome_unknown], or
    [Cleanup_unconfirmed].

    A cancelled caller gets Eio's cancellation exception, after the cleanup;
    the outcome is then only in the observer's record. Without a record the run
    was cancelled before its start and nothing ran. A program that is ended,
    or whose application dies, may see the end of its input early: one that acts
    on its input must be able to tell a whole input from a cut one. *)
val run : runner -> Scope.t -> invocation -> (result, Error.t) Stdlib.result

(** How many times the observer raised; those exceptions are dropped. *)
val observer_failures : runner -> int
