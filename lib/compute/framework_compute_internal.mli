type t
type ('input, 'output) job
type error = Closed | Busy | Not_registered | Invalid_input | Invalid_output | Worker_failed
type 'a bound
type registration = Job : ('input, 'output) job -> registration
type declaration_error = Invalid_name
type startup_error = Invalid_config | Invalid_registry

val integer : min:int -> max:int -> int bound option
val bytes : max_bytes:int -> string bound option
val job : name:string -> input:'input bound -> output:'output bound ->
  ('input -> 'output) -> (('input, 'output) job, declaration_error) result
val run : t -> ('input, 'output) job -> 'input -> ('output, error) result
val with_pool : domain_mgr:_ Eio.Domain_manager.t -> workers:int -> max_waiting:int ->
  registration list -> (t -> 'a) -> ('a, startup_error) result
