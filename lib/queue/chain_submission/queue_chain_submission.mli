(** Submission authority for ordered job chains in a bound registry.
    [Recorded] is a scoped test observation. Live submissions return [Observed]
    for a confirmed matching chain or [Retired] for prior use of the ID.
    Reconcile [Commit_unknown] and [Indeterminate] with the reviewed producer. *)
type outcome = Recorded | Observed | Not_observed | Retired | Conflict | Invalid
             | Full | Commit_unknown | Indeterminate | Unavailable | Closed

type 'step request = private {
  id:Queue_declaration.Chain_key.id;
  trace:Framework_core.Trace_id.t option;
  steps:'step list;
  on_success:'step option;
  on_failure:'step option;
}

type step = Step : 'a Queue_declaration.job * 'a -> step
val step : 'a Queue_declaration.job -> 'a -> step
type submitter = (step request,outcome) Queue_submission_capability.bound

val submit : ?trace:Framework_core.Trace_id.t -> submitter -> Queue_declaration.Chain_key.id ->
  steps:step list -> ?on_success:step -> ?on_failure:step -> unit -> outcome

module Routed : sig
  type step = private Step : 'a Queue_declaration.job * 'a * Queue_declaration.Queue.t option -> step
  val step : ?destination:Queue_declaration.Queue.t -> 'a Queue_declaration.job -> 'a -> step
  type submitter =
    (Queue_declaration.Queue.t option * step request,outcome) Queue_submission_capability.bound
  val submit : ?trace:Framework_core.Trace_id.t -> ?default:Queue_declaration.Queue.t ->
    submitter -> Queue_declaration.Chain_key.id -> steps:step list ->
    ?on_success:step -> ?on_failure:step -> unit -> outcome
end
