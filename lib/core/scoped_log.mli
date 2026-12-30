(** Bounded structured logging for a live request or worker attempt. *)
type t
type level = Debug | Info | Warn | Error
type marker = Checkpoint | Completed | Deferred | Refused
type result = Recorded | Closed | Limited | Dropped

(** A scope accepts up to 16 application records. The quota includes records
    refused by the sink. Scope cancellation propagates. *)
val emit : t -> level -> marker -> result

type record

(** Fixed source, event and optional canonical trace fields. Application
    records also contain a fixed level and marker. Queue job-attempt
    lifecycle records also contain the job ID after the event. *)
val fields : record -> (string * string) list

(** Sink and scope construction belong to reviewed runtime adapters. *)
module Adapter : sig
  type sink
  type source = Http | Queue
  type lifecycle =
    | Started | Returned | Retry_requested | Rejected | Failed | Cancelled
    | Timed_out | Disconnected | Ownership_lost

  (** The callback offers one record to a synchronous, nonblocking destination.
      Buffering and export are owned by the reviewed application. An ordinary callback
      failure or attempted effect suspension drops that record.
      Out-of-memory and stack-overflow exceptions propagate through nested
      [Fun.protect] finalizers with their available backtrace. *)
  val sink : (record -> unit) -> sink

  module Buffer : sig
    type t
    type batch = {records : record list; dropped : int}

    (** Accept capacities from 1 to 4096 records. *)
    val create : capacity:int -> t option

    (** Producers try the buffer mutex once. A full or busy buffer drops the
        record. Accounting uses an atomic counter and may retry under
        contention. No caller-provided code runs on this path. *)
    val sink : t -> sink

    (** Return retained records in insertion order and reset the drop counter.
        Drops are counted up to [max_int] between drains. This operator call
        can wait for another domain using the buffer. *)
    val drain : t -> batch
  end

  (** Fixed-cardinality lifecycle counters for reviewed monitoring. The keys
      are every source and lifecycle event and every application level; all
      are present in each snapshot. *)
  module Counters : sig
    type t
    type lifecycle_counts = {
      started : int; returned : int; retry_requested : int; rejected : int; failed : int;
      cancelled : int; timed_out : int; disconnected : int; ownership_lost : int;
    }
    type snapshot = {
      http : lifecycle_counts; queue : lifecycle_counts; debug : int; info : int; warn : int; error : int;
    }

    val create : unit -> t

    (** Count each record offered to the returned sink, then forward it. A
        lifecycle record counts under its source and event, an application
        record under its level. Counting is a saturating atomic increment that
        runs before and independently of [forward]: a full buffer or a failing
        or suspending callback still leaves the record counted. No
        caller-provided code runs while counting. Records refused before the
        sink (a closed scope or an exhausted quota) are not counted. Ownership
        follows [forward] ([owned_here]). *)
    val sink : t -> forward:sink -> sink

    (** Read every counter. With [reset], each counter is read and zeroed in
        one atomic exchange, so no increment is lost or counted twice; the
        snapshot is consistent per counter, not across counters. *)
    val snapshot : t -> reset:bool -> snapshot

    (** The saturating increment used for every key: it stops at [max_int]
        and may retry under contention. Exposed for its bound test. *)
    val increment : int Atomic.t -> unit
  end

  (** [false] for a callback sink created on another domain, or a counted
      sink that forwards to one. *)
  val owned_here : sink -> bool
  val logger : sink -> source:source -> trace:Trace_id.t option -> allow:(unit -> bool) -> t
  val lifecycle : sink -> source:source -> trace:Trace_id.t option -> lifecycle -> unit

  (** A queue job-attempt lifecycle record. Its fields are [source], [event],
      [job] (the canonical positive decimal job ID) and then the optional
      trace. HTTP records never carry a job field. Raises [Invalid_argument]
      for a non-positive job ID. Fatal sink errors propagate as for
      [lifecycle]. *)
  val queue_lifecycle : sink -> job:int64 -> trace:Trace_id.t option -> lifecycle -> unit

  (** Runtime adapters can supply their own fatal classifier to handle
      runtime-specific exception aggregates. It must propagate fatal errors
      with their originating trace and return for ordinary callback errors. *)
  val logger_with_errors : on_error:(exn * Printexc.raw_backtrace -> unit) ->
    sink -> source:source -> trace:Trace_id.t option -> allow:(unit -> bool) -> t
  val lifecycle_with_errors : on_error:(exn * Printexc.raw_backtrace -> unit) ->
    sink -> source:source -> trace:Trace_id.t option -> lifecycle -> unit
end
