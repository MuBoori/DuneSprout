type outcome = Accepted | Active_duplicate | Conflict | Invalid | Full
  | Commit_unknown | Indeterminate | Unavailable | Closed
type 'a submitter
val issue : (operation_id:string -> 'a -> delay_ms:int64 -> outcome) -> 'a submitter
val submit : 'a submitter -> operation_id:string -> 'a -> delay_ms:int64 -> outcome

type ('request,'outcome) bound
val bind_group : ('request -> 'outcome) -> ('request,'outcome) bound
val send_group : ('request,'outcome) bound -> 'request -> 'outcome
val bind_batch : ('request -> 'outcome) -> ('request,'outcome) bound
val send_batch : ('request,'outcome) bound -> 'request -> 'outcome
