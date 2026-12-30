type 'a publisher = 'a Event_capability.publisher
type decision = Accept | Refuse
type disposition = Event_capability.disposition = Accepted | Refused | Failed
type step = Event_capability.step = { listener : string; version : int; disposition : disposition }
type error = Event_capability.error = Invalid_payload | Busy | Closed | Full
type report = (step list, error) result
let publish = Event_capability.publish
type 'a deferred_publisher = 'a Event_capability.deferred_publisher
let defer = Event_capability.defer
