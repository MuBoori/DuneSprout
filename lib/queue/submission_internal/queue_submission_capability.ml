type outcome = Accepted | Active_duplicate | Conflict | Invalid | Full
  | Commit_unknown | Indeterminate | Unavailable | Closed
type 'a submitter = Submit of (operation_id:string -> 'a -> delay_ms:int64 -> outcome)
let issue send = Submit send
let submit (Submit send) = send

type ('request,'outcome) bound = Bound of ('request -> 'outcome)
let bind_group send = Bound send
let send_group (Bound send) = send
let bind_batch = bind_group
let send_batch = send_group
