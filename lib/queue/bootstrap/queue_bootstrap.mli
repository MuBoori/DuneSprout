type declaration = Declare : 'a Queue_declaration.job -> declaration
type handler_result = Done | Retry | Reject
type 'a context
type binding
type registry
type registry_error = Invalid_declaration | Duplicate_job | Missing_handler

val bind : 'a Queue_declaration.job -> ('a context -> 'a -> handler_result) -> binding

(** Acquires dependencies for one admitted attempt. The provider receives its
    decoded payload after the durable claim. [call] checks the originating
    handler and revokes access before child drain and reverse release. *)
module Lifecycle : sig
  type 'a provider
  type error = Duplicate_provider of string | Unavailable_provider of string | Cleanup_failed of string
  exception Provider_failed of error
  type ('input,'output) service
  type service_error = Closed

  val return : 'a -> 'a provider
  val bind : 'a provider -> ('a -> 'b provider) -> 'b provider
  val resource : name:string ->
    acquire:(sw:Eio.Switch.t -> ('a,unit) result) -> release:('a -> unit) -> 'a provider
  val call : ('input,'output) service -> 'input -> ('output,service_error) result

  module Graph : Framework_core.Provider_plan.Graph
    with type switch = Eio.Switch.t and type 'a provider = 'a provider

  (** An unavailable provider requests retry after successful cleanup.
      Duplicate providers and cleanup failures after a normal result or
      unavailable provider raise [Provider_failed]. *)
  val bind_job : 'payload Queue_declaration.job ->
    provider:('payload -> ('input -> 'output) provider) ->
    (('input,'output) service -> 'payload context -> 'payload -> handler_result) -> binding
end
val registry : declaration list -> binding list -> (registry, registry_error) result
val declarations : registry -> declaration list
val registered_jobs : registry -> (string * int) list

(** Check membership of the exact typed declaration, including its codec witness. *)
val contains : registry -> 'a Queue_declaration.job -> bool

(** Resolve the destination for an exact registered standalone declaration.
    Ordinary bindings accept no override and return [None]. *)
val standalone_destination : ?destination:Queue_declaration.Queue.t -> registry ->
  'a Queue_declaration.job -> (Queue_declaration.Queue.t option,registry_error) result

(** Immutable correlation metadata of this job. It carries no receipt authority. *)
val trace : 'a context -> Framework_core.Trace_id.t option

(** Optional logger scoped to this running handler attempt. *)
val logger : 'a context -> Framework_core.Scoped_log.t option

(** The handler can request only its own reservation's local effect. *)
val record_receipt : 'a context -> bool

(** Reviewed worker composition. Decoding selects the exact original binding.
    Preparing does not invoke the handler. *)
val prepare : registry -> 'a Queue_declaration.job -> string ->
  (record:(unit -> bool) -> handler_result) option

val prepare_traced : registry -> 'a Queue_declaration.job -> string ->
  (record:(unit -> bool) -> trace:Framework_core.Trace_id.t option -> handler_result) option

val prepare_scoped : registry -> 'a Queue_declaration.job -> string ->
  (record:(unit -> bool) -> trace:Framework_core.Trace_id.t option ->
   logger:Framework_core.Scoped_log.t option -> handler_result) option

(** Reviewed worker path. Decode without running providers or handlers, then
    install receipt and logger access only inside [enter]. *)
type invocation = active:(unit -> bool) -> record:(unit -> bool) ->
  logger:Framework_core.Scoped_log.t option -> handler_result
type prepared = trace:Framework_core.Trace_id.t option -> enter:(invocation -> handler_result) -> handler_result
val prepare_attempt : registry -> 'a Queue_declaration.job -> string -> prepared option

(** Shared preflight for registered batch members and callbacks. Each entry
    has its stable storage position, exact declaration, enum code and route. *)
module Job_batch : sig
  type encoded = private Encoded : int * 'a Queue_declaration.job * string *
    Queue_declaration.Queue.t option -> encoded
  val compile_default : registry -> members:Queue_batch_submission.step list ->
    ?on_success:Queue_batch_submission.step -> ?on_failure:Queue_batch_submission.step ->
    unit -> (encoded list,registry_error) result
  val compile_routed : registry -> ?default:Queue_declaration.Queue.t ->
    members:Queue_batch_submission.Routed.step list -> ?on_success:Queue_batch_submission.Routed.step ->
    ?on_failure:Queue_batch_submission.Routed.step -> unit -> (encoded list,registry_error) result
end

(** Ordered chain preflight shared by durable submission and scoped test composition. *)
module Chain : sig
  type encoded = private Encoded : 'a Queue_declaration.job * string * Queue_declaration.Queue.t option -> encoded
  type routing = private { default:Queue_declaration.Queue.t option }
  type plan = private {
    steps:encoded list;
    success_callback:encoded option;
    failure_callback:encoded option;
    routing:routing option;
  }
  val plan_with_callbacks : registry -> ?on_success:Queue_chain_submission.step ->
    ?on_failure:Queue_chain_submission.step -> Queue_chain_submission.step list -> (plan,registry_error) result
  val plan_routed : registry -> ?default:Queue_declaration.Queue.t ->
    ?on_success:Queue_chain_submission.Routed.step -> ?on_failure:Queue_chain_submission.Routed.step ->
    Queue_chain_submission.Routed.step list -> (plan,registry_error) result
end
