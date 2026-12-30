(** Program declarations, invocations and their admission (outbound-02; spec
    2.1, N8 and N10). Nothing here starts a program. *)

type effect_kind = Read_only | Effectful
type limits = {
  max_stdin : int;      (** bytes, 0 to 16 MiB *)
  max_stdout : int;     (** bytes, 0 to 16 MiB *)
  max_stderr : int;     (** bytes, 0 to 64 KiB *)
  cpu_seconds : int;    (** 1 to 300 *)
  file_bytes : int;     (** largest written file, 0 to 1 GiB *)
  open_files : int;     (** 8 to 256 *)
  address_space : int;  (** bytes, whole MiB from 64 MiB to 8 GiB; Linux only *)
}

(** Each 50 to 600 000. *)
type timeouts = { idle_ms : int; total_ms : int }

type declaration_error = Invalid_name | Invalid_arguments | Invalid_environment | Invalid_exits
  | Invalid_limits | Invalid_timeouts | Invalid_concurrency

(** Whether a text may be [argv[0]]: one base name of printable ASCII without
    spaces or a leading [-], and no [Refused_names] name. *)
val valid_argv0 : string -> bool

(** What the operator, the registry and the runner see of a program. Only
    [declare] makes one, so [==] tells whether two are the same declaration. *)
type declaration = private {
  name : string;
  argv0 : string option;  (** [None]: the base name of the program's file *)
  environment : (string * string) list;
  accepted_exits : int list;
  effect_kind : effect_kind;
  limits : limits;
  timeouts : timeouts;
  max_concurrent : int;
}

(** Programs and invocations are opaque to polymorphic operations: [=] and
    [Hashtbl.hash] follow the identity, and the order of [compare] has no
    meaning. None depends on the content. [Marshal] raises [Invalid_argument]
    without [Closures] and serializes the content with it: only the policy
    checker's refusal of [Marshal] prevents that. *)

type 'f t
type packed = Program : 'f t -> packed

(** A declaration, its argument values and the input. *)
type invocation

val declare : name:string -> args:('f, invocation) Args.t -> ?argv0:string ->
  ?environment:(string * string) list -> ?accepted_exits:int list -> effect_kind:effect_kind -> limits:limits ->
  timeouts:timeouts -> max_concurrent:int -> unit -> ('f t, declaration_error) result
val declaration : 'f t -> declaration

(** The declared arguments after argv[0], for discovery. *)
val shape : 'f t -> Args.element list

(** [invoke ?stdin program] is the function of the program's argument values. A
    refused value does not raise: it is kept as such until [admit]. Only a
    choice key that is not a plain, acyclic value can make it raise or loop.
    An unfinished call is a closure: comparing it raises, and its hash does not
    depend on the input or the values given so far. *)
val invoke : ?stdin:string -> 'f t -> 'f
val invoked : invocation -> declaration

type admitted = { argv : string list; stdin : string }

(** Admission of the values and the input. [base_name] is argv[0] of a program
    that declares none. Registration, state, scope and slots are the caller's. *)
val admit : base_name:string -> invocation -> (admitted, Error.t) result

(** What a test double learns of an invocation (outbound-03). It is behind an
    object, so a structural dump does not show it. *)
module Recorded : sig
  type t

  (** After [argv[0]]. *)
  val arguments : t -> string list

  val input : t -> string
end
val recorded : admitted -> Recorded.t
