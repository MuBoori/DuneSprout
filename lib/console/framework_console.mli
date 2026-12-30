(** Typed, explicitly composed commands. Supply pure Cmdliner argument terms
    and pass the resulting term to the application's normal command registry. *)

type command_name
val command_name : string -> (command_name, [ `Invalid_name ]) result

type input_limit
val input_limit : int -> (input_limit, [ `Invalid_limit ]) result

type input_policy = No_input | Read_at_most of input_limit
type mode = Text | Json
type interaction = Noninteractive | Interactive

type terminal
val streams :
  ?read:(int -> (string, unit) result) ->
  stdout:(string -> (unit, unit) result) ->
  stderr:(string -> (unit, unit) result) ->
  unit -> terminal
(** Reviewed process composition. A source takes a maximum number of bytes and
    returns a chunk or an empty string at EOF. A sink reports write failure.
    No default source is installed. *)

type context
(** Access is scoped to this synchronous invocation and its OCaml domain. *)


val input : context -> string option
val diagnostic : context -> string -> unit
(** Write to the diagnostic sink during the invocation. Release hooks share
    its 16,384-byte budget. Crossing the limit or a sink error makes the exit
    nonzero. A context retained after the invocation has closed is inert. *)

module Prompt : sig
  type label
  val label : string -> (label, [ `Invalid_label ]) result
  (** A nonblank line of printable ASCII, up to 120 bytes. *)

  type 'a choices
  val choices : (label * 'a) list -> ('a choices, [ `Invalid_choices ]) result
  (** One to sixteen distinctly labeled typed values. *)

  type error =
    | Disabled | Unavailable | End_of_input | Invalid_answer
    | Input_failed | Limit | Output_failed | Closed

  val confirm : context -> label -> (bool, error) result
  val select : context -> label -> 'a choices -> ('a, error) result
  (** Each invocation admits up to four answers of at most 64 bytes. A failed
      prompt closes prompt input for the invocation. Noninteractive mode
      returns [Disabled] before consulting the terminal adapter. *)
end

module Progress : sig
  type t
  type error = Invalid_progress | Limit | Output_failed | Closed

  val start : context -> Prompt.label -> total:int -> (t, error) result
  val update : t -> int -> (unit, error) result
  (** Emit increasing counts from zero through the declared total (at most
      1,000,000). All progress handles share an invocation's 64-event cap
      and stderr diagnostic byte budget. *)
end

type prompt_io_error = [ `Unavailable | `End_of_input | `Input_failed | `Limit | `Output_failed ]

module Prompt_adapter : sig
  val attach :
    ask:(emit:(unit -> bool) -> limit:int -> (string, prompt_io_error) result) ->
    terminal -> terminal
  (** Reviewed composition only. Verify the input device before [emit].
      The adapter reads one bounded line only after successful emission. *)
end

type failure
val failure : status:int -> code:string -> message:string ->
  (failure, [ `Invalid_failure ]) result

val interrupted : [ `Interrupt | `Terminate ] -> failure
(** Return the conventional status 130 for SIGINT or 143 for SIGTERM. *)

type success
val success : text:string -> Yojson.Basic.t -> success

type 'a scope
val no_scope : unit scope
val scope :
  acquire:(context -> ('a, failure) result) -> release:(context -> 'a -> unit) -> 'a scope
val both : 'a scope -> 'b scope -> ('a * 'b) scope
(** Acquire left to right, release right to left, including exceptional exit.
    Only successful acquisitions are released. *)

val deferred_term :
  ?propagate:(exn -> bool) -> ?interaction:('args -> interaction) -> command:command_name -> terminal:terminal -> hooks:'resource scope ->
  mode:('args -> mode) -> input:('args -> input_policy) ->
  'args Cmdliner.Term.t -> (context -> 'args -> 'resource -> (success, failure) result) ->
  (unit -> int) Cmdliner.Term.t
(** Parse arguments and return a body for a registry that checks admission
    before invoking it. Keep argument converters pure. Console input, scope
    acquisition, the handler and result output start only when the body runs. *)

val term :
  ?propagate:(exn -> bool) -> ?interaction:('args -> interaction) -> command:command_name -> terminal:terminal -> hooks:'resource scope ->
  mode:('args -> mode) -> input:('args -> input_policy) ->
  'args Cmdliner.Term.t -> (context -> 'args -> 'resource -> (success, failure) result) ->
  int Cmdliner.Term.t
(** Argument parsing, help and version have normal Cmdliner behavior. The
    selected term admits input before resource acquisition. The framework
    reads at most the declared byte count plus one for overflow detection.
    It writes one result of at most 65,536 bytes, including a final newline,
    on stdout for JSON and text success or stderr for a text failure.
    Text failures share stderr's diagnostic budget.
    Oversized input returns status 2. An output bound or a stream failure
    returns status 5. Ordinary exceptions during selected execution produce a
    fixed failure. Portable interruption and fatal exceptions propagate,
    including when wrapped by [Fun.Finally_raised]. An optional total
    [propagate] classifier can identify additional runtime shutdown causes.
    An explicit [interaction] policy requires [No_input]. [Interactive]
    opts into prompts. [Noninteractive] forbids input. Omitting the policy
    preserves the ordinary bounded whole-input path. *)
