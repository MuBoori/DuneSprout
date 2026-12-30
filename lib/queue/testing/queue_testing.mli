(** Test-only composition for application code that receives a submitter. *)
type recording = {
  job_name:string;
  job_version:int;
  destination:Queue_declaration.Queue.t;
  code:string;
  delay_ms:int64;
}
type error = Invalid_capacity | Invalid_declaration

(** One scoped recorder for an exact registered declaration and destination.
    Capacity is 1..256 valid calls, including repeated operation IDs. The
    snapshot follows acceptance order. Leaving the callback revokes all
    copies of its submitter, including on exception. *)
val with_fake : ?destination:Queue_declaration.Queue.t -> capacity:int ->
  Queue_bootstrap.registry -> 'a Queue_declaration.job -> ('a Queue_submission.submitter -> 'b) ->
  ('b * recording list,error) result

(** Independent batch submission intent. Each valid call consumes one slot,
    including a repeated batch key. Records retain declared codes, destinations
    and the requested trace. Batch keys and application values are discarded. *)
module Job_batch : sig
  type member = {job_name:string;job_version:int;destination:Queue_declaration.Queue.t;code:string}
  type routing = Default | Named of Queue_declaration.Queue.t option
  type recording = {
    routing:routing; members:member list; on_success:member option; on_failure:member option;
    trace:Framework_core.Trace_id.t option;
  }

  val with_fake : capacity:int -> Queue_bootstrap.registry -> (Queue_batch_submission.submitter -> 'a) ->
    ('a * recording list,error) result
  module Routed : sig
    val with_fake : capacity:int -> Queue_bootstrap.registry -> (Queue_batch_submission.Routed.submitter -> 'a) ->
      ('a * recording list,error) result
  end
end

(** Ordered chain submission intent. Capacity is 1..256 accepted calls,
    including repeated chain keys. Scope exit revokes every handle. Records
    retain resolved step and callback metadata and the origin requested on this call. *)
module Chain : sig
  type step = Job_batch.member = {job_name:string;job_version:int;destination:Queue_declaration.Queue.t;code:string}
  type routing = Job_batch.routing = Default | Named of Queue_declaration.Queue.t option
  type recording = {
    routing:routing; steps:step list; on_success:step option; on_failure:step option;
    trace:Framework_core.Trace_id.t option;
  }
  val with_fake : capacity:int -> Queue_bootstrap.registry -> (Queue_chain_submission.submitter -> 'a) ->
    ('a * recording list,error) result
  module Routed : sig
    val with_fake : capacity:int -> Queue_bootstrap.registry -> (Queue_chain_submission.Routed.submitter -> 'a) ->
      ('a * recording list,error) result
  end
end
