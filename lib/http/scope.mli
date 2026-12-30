type t
exception Invalid_scope
val current_trace : unit -> Framework_core.Trace_id.t option
val current_logger : unit -> Framework_core.Scoped_log.t option
val with_request : ?trace:Framework_core.Trace_id.t -> ?log_sink:Framework_core.Scoped_log.Adapter.sink -> clock:_ Eio.Time.Mono.t -> expires:Mtime.t -> (t -> 'a) -> 'a
val with_handler : t -> (unit -> 'a) -> 'a
val check_handling : t -> unit
val mark_handler_failure : t -> unit
val handler_failed : t -> bool
val check_writing : t -> unit
val consume_bound : t -> unit
val fork_handler_daemon : t -> (unit -> [ `Stop_daemon ]) -> unit

type service_error = Closed
type ('input,'output) service
val with_service : t -> ('input -> 'output) -> (('input,'output) service -> 'a) -> 'a
val call_service : ('input,'output) service -> 'input -> ('output,service_error) result
