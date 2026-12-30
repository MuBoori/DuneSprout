(** Reviewed composition of a bounded CPU service on an Eio domain manager. *)
type 'a bound = 'a Framework_compute_internal.bound
type registration = Framework_compute_internal.registration =
  | Job : ('input, 'output) Framework_compute.job -> registration
type declaration_error = Framework_compute_internal.declaration_error = Invalid_name
type startup_error = Framework_compute_internal.startup_error = Invalid_config | Invalid_registry

val integer : min:int -> max:int -> int bound option
val bytes : max_bytes:int -> string bound option
(** Immutable binary strings. The maximum may range from zero to 262,144 bytes. *)

val job : name:string -> input:'input bound -> output:'output bound ->
  ('input -> 'output) -> (('input, 'output) Framework_compute.job, declaration_error) result
(** Declare a reviewed top-level kernel with bounded runtime and working set.
    Kernels may not retain state, access request capabilities or perform I/O.
    This constructor validates the declaration name. Source review and build
    policy are responsible for kernel behavior. *)

val with_pool : domain_mgr:_ Eio.Domain_manager.t -> workers:int -> max_waiting:int ->
  registration list -> (Framework_compute.t -> 'a) -> ('a, startup_error) result
(** Accept one to four workers, zero to 64 waiting positions, and one to 32
    unique job names. At scope exit, close admission, settle already accepted
    work, and join the worker domains before returning or propagating the
    callback exception. Executor infrastructure exceptions propagate through
    the surrounding Eio scope. A nonterminating kernel prevents shutdown. *)
