(** Ordinary application facade. A publisher authorizes one typed event. *)
type 'a publisher = 'a Event_capability.publisher
type decision = Accept | Refuse
type disposition = Event_capability.disposition = Accepted | Refused | Failed
type step = Event_capability.step = { listener : string; version : int; disposition : disposition }
type error = Event_capability.error = Invalid_payload | Busy | Closed | Full
type report = (step list, error) result

(** Steps are returned in invocation order. Refusal or failure ends dispatch. *)
val publish : 'a publisher -> 'a -> report

(** A publisher bound to one active transaction. [defer] stages a typed
    notification on its originating fiber, between repository joins. Only a
    confirmed commit can launch its listeners. *)
type 'a deferred_publisher = 'a Event_capability.deferred_publisher
val defer : 'a deferred_publisher -> 'a -> (unit, error) result
