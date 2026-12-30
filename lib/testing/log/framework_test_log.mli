(** Test-only structured log capture. A capture retains only the fixed record
    fields of [Framework_core.Scoped_log.fields]: [source], [event], the
    optional [level] and [marker] of application records, the [job] of queue
    job-attempt lifecycle records and the optional canonical [trace_id].
    Assertion failures are closed categories and never contain record
    values. *)

type fields = (string * string) list

(** Yield a sink to the test composition for the duration of the callback and
    return the retained records in arrival order with the number of dropped
    records. Capacity is 1 to 4096 records. A full or busy capture drops the
    record and counts it, saturating at [max_int]. The sink is revoked when
    the callback returns, raises or is cancelled: later records are dropped
    and never counted or returned. Like every [Scoped_log.Adapter.sink], it
    records the creating domain, and the multicore HTTP worker bootstraps
    refuse a sink owned by another domain ([Scoped_log.Adapter.owned_here]). The
    capture itself is thread-safe (a mutex and atomics) and accepts records
    written from other domains. *)
val with_capture : capacity:int -> (Framework_core.Scoped_log.Adapter.sink -> 'a) ->
  ('a * (fields list * int), [ `Invalid_capacity ]) result

type event =
  | Lifecycle of Framework_core.Scoped_log.Adapter.lifecycle
  | Application of Framework_core.Scoped_log.level * Framework_core.Scoped_log.marker

type assertion = Missing_record | Event_mismatch | Count_mismatch

(** The record at zero-based position [at] has exactly this source and event.
    Job and trace fields are not compared. *)
val expect_event : fields list -> at:int -> source:Framework_core.Scoped_log.Adapter.source ->
  event -> (unit, assertion) result

(** Exactly [count] records have this source and event. *)
val expect_count : fields list -> source:Framework_core.Scoped_log.Adapter.source ->
  event -> int -> (unit, assertion) result
