module D = Queue_declaration
type outcome = Recorded | Observed | Not_observed | Retired | Conflict | Invalid
             | Full | Commit_unknown | Indeterminate | Unavailable | Closed

type 'step request = {
  id:D.Chain_key.id;
  trace:Framework_core.Trace_id.t option;
  steps:'step list;
  on_success:'step option;
  on_failure:'step option;
}

type step = Step : 'a D.job * 'a -> step
let step job value = Step (job,value)
type submitter = (step request,outcome) Queue_submission_capability.bound

let submit ?trace submitter id ~steps ?on_success ?on_failure () =
  Queue_submission_capability.send_group submitter {id;trace;steps;on_success;on_failure}

module Routed = struct
  type step = Step : 'a D.job * 'a * D.Queue.t option -> step
  let step ?destination job value = Step (job,value,destination)
  type submitter = (D.Queue.t option * step request,outcome) Queue_submission_capability.bound
  let submit ?trace ?default submitter id ~steps ?on_success ?on_failure () =
    Queue_submission_capability.send_group submitter (default,{id;trace;steps;on_success;on_failure})
end
