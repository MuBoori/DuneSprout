(** Reviewed local notification after confirmation of one PostgreSQL unit. *)
type 'a target
type scope
type outcome = Finished of Framework_events.report | Interrupted | Not_started
type notification = {event : string; version : int; outcome : outcome}
type 'a confirmed = {value : 'a; notifications : notification list}

val bind : Event_bootstrap.registry -> 'a Event_bootstrap.event ->
  ('a target, Event_bootstrap.registry_error) result
val publisher : scope -> 'a target -> 'a Framework_events.deferred_publisher
val max_notifications : int

(** Up to eight notifications may be staged across targets. When the outer
    commit is confirmed and its checkout has been returned, dispatch each in
    staging order and preserve its result beside the confirmed business
    value. Refusal and ordinary listener failure are local to one notification.
    Cancellation during dispatch records [Interrupted] and leaves later
    notifications [Not_started]. Cancellation detected before launch skips
    the remaining notifications.

    A failed or unknown commit discards the staged list. Earlier cancellation,
    process exit and fatal runtime exceptions can prevent any report. The
    application may inspect durable business state independently. *)
val run : pool:Framework_db.Postgres.pool ->
  (Framework_db.Postgres.Unit_of_work.t -> scope -> ('a, Framework_db.Error.t) result) ->
  ('a confirmed, Framework_db.Error.t) result
