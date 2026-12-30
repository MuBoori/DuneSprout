type 'a submitter = 'a Queue_submission_capability.submitter
type outcome = Queue_submission_capability.outcome =
  | Accepted | Active_duplicate | Conflict | Invalid | Full
  | Commit_unknown | Indeterminate | Unavailable | Closed
let submit = Queue_submission_capability.submit
