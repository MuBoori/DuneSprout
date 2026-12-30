type disposition = Accepted | Refused | Failed
type step = { listener : string; version : int; disposition : disposition }
type error = Invalid_payload | Busy | Closed | Full
type report = (step list, error) result
type 'a publisher
val issue : ('a -> report) -> 'a publisher
val publish : 'a publisher -> 'a -> report
type 'a deferred_publisher
val issue_deferred : ('a -> (unit, error) result) -> 'a deferred_publisher
val defer : 'a deferred_publisher -> 'a -> (unit, error) result
