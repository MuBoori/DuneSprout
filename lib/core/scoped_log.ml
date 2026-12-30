type level = Debug | Info | Warn | Error
type marker = Checkpoint | Completed | Deferred | Refused
type result = Recorded | Closed | Limited | Dropped

type source = Http | Queue
type lifecycle =
  | Started | Returned | Retry_requested | Rejected | Failed | Cancelled
  | Timed_out | Disconnected | Ownership_lost
type event = Application of level * marker | Lifecycle of lifecycle
(* Only queue job-attempt lifecycle records carry a positive job ID. *)
type record = {source:source; trace:Trace_id.t option; event:event; job:int64 option}
type buffer = {
  slots : record option array;
  mutable used : int;
  lock : Mutex.t;
  dropped : int Atomic.t;
}
(* One saturating counter per source x lifecycle event, then one per level. *)
type counters = int Atomic.t array
type sink =
  | Callback of { owner : Domain.id; write : record -> unit }
  | Bounded of buffer
  | Counted of counters * sink

type t = {on_error:exn * Printexc.raw_backtrace -> unit; sink:sink; source:source; trace:Trace_id.t option; allow:unit -> bool; remaining:int Atomic.t}

let level = function Debug -> "debug" | Info -> "info" | Warn -> "warn" | Error -> "error"
let marker = function
  | Checkpoint -> "checkpoint" | Completed -> "completed"
  | Deferred -> "deferred" | Refused -> "refused"
let lifecycle = function
  | Started -> "started" | Returned -> "returned" | Retry_requested -> "retry_requested"
  | Rejected -> "rejected" | Failed -> "failed" | Cancelled -> "cancelled"
  | Timed_out -> "timed_out" | Disconnected -> "disconnected" | Ownership_lost -> "ownership_lost"

let fields (record : record) =
  let source = match record.source with Http -> "http" | Queue -> "queue" in
  let trace = match record.trace with None -> [] | Some id -> [Trace_id.log_field id] in
  let event = match record.event with
    | Application (severity, point) ->
        ["event", "application"; "level", level severity; "marker", marker point]
    | Lifecycle point -> ["event", lifecycle point] in
  let job = match record.job with None -> [] | Some id -> ["job", Int64.to_string id] in
  ("source", source) :: event @ job @ trace

exception Sink_suspended

let rec propagate_fatal (error, bt) = match error with
  | Out_of_memory | Stack_overflow -> Printexc.raise_with_backtrace error bt
  | Fun.Finally_raised inner -> propagate_fatal (inner, bt)
  | _ -> ()

let deliver_callback on_error write record =
  let suspended = ref false in
  Effect.Deep.match_with write record {
    retc = (fun () -> if !suspended then Dropped else Recorded);
    exnc = (fun error -> on_error (error, Printexc.get_raw_backtrace ()); Dropped);
    effc = fun (type a) (_ : a Effect.t) ->
      Some (fun (continuation : (a,result) Effect.Deep.continuation) ->
        suspended := true;
        Effect.Deep.discontinue continuation Sink_suspended);
  }

let rec count_drop counter =
  let old = Atomic.get counter in
  if old < max_int && not (Atomic.compare_and_set counter old (old + 1)) then count_drop counter

let offer buffer record =
  let inserted =
    Mutex.try_lock buffer.lock &&
    Fun.protect ~finally:(fun () -> Mutex.unlock buffer.lock) (fun () ->
      if buffer.used = Array.length buffer.slots then false
      else begin
        buffer.slots.(buffer.used) <- Some record;
        buffer.used <- buffer.used + 1;
        true
      end)
  in
  if inserted then Recorded else (count_drop buffer.dropped; Dropped)

let lifecycle_index = function
  | Started -> 0 | Returned -> 1 | Retry_requested -> 2 | Rejected -> 3 | Failed -> 4 | Cancelled -> 5
  | Timed_out -> 6 | Disconnected -> 7 | Ownership_lost -> 8
let lifecycle_keys = 9
let source_index = function Http -> 0 | Queue -> 1
let level_index = function Debug -> 0 | Info -> 1 | Warn -> 2 | Error -> 3
let counter_keys = 2 * lifecycle_keys + 4

(* Fixed arithmetic on atomics only: no caller code runs while counting. *)
let count counters record =
  let key = match record.event with
    | Lifecycle event -> source_index record.source * lifecycle_keys + lifecycle_index event
    | Application (severity, _) -> 2 * lifecycle_keys + level_index severity in
  count_drop counters.(key)

let rec deliver on_error sink record =
  match sink with
  | Callback callback -> deliver_callback on_error callback.write record
  | Bounded buffer -> offer buffer record
  | Counted (counters, forward) -> count counters record; deliver on_error forward record

let rec reserve remaining =
  let count = Atomic.get remaining in
  count > 0 && (Atomic.compare_and_set remaining count (count - 1) || reserve remaining)

let emit t level marker =
  if not (t.allow ()) then Closed
  else if not (reserve t.remaining) then Limited
  else deliver t.on_error t.sink {source=t.source; trace=t.trace; event=Application (level,marker); job=None}

module Adapter = struct
  type nonrec sink = sink
  type nonrec source = source = Http | Queue
  type nonrec lifecycle = lifecycle =
    | Started | Returned | Retry_requested | Rejected | Failed | Cancelled
    | Timed_out | Disconnected | Ownership_lost

  module Buffer = struct
    type t = buffer
    type batch = {records : record list; dropped : int}

    let create ~capacity =
      if capacity < 1 || capacity > 4096 then None
      else Some {slots=Array.make capacity None; used=0; lock=Mutex.create (); dropped=Atomic.make 0}

    let sink buffer = Bounded buffer

    let drain buffer = Mutex.protect buffer.lock (fun () ->
      let records = ref [] in
      for index = buffer.used - 1 downto 0 do
        records := Option.get buffer.slots.(index) :: !records
      done;
      Array.fill buffer.slots 0 buffer.used None;
      buffer.used <- 0;
      {records = !records; dropped = Atomic.exchange buffer.dropped 0})
  end
  module Counters = struct
    type t = counters
    type lifecycle_counts = {
      started : int; returned : int; retry_requested : int; rejected : int; failed : int;
      cancelled : int; timed_out : int; disconnected : int; ownership_lost : int;
    }
    type snapshot = {
      http : lifecycle_counts; queue : lifecycle_counts; debug : int; info : int; warn : int; error : int;
    }

    let create () = Array.init counter_keys (fun _ -> Atomic.make 0)
    let sink counters ~forward = Counted (counters, forward)
    let increment = count_drop

    let snapshot counters ~reset =
      let read key = if reset then Atomic.exchange counters.(key) 0 else Atomic.get counters.(key) in
      let events source =
        let at event = read (source_index source * lifecycle_keys + lifecycle_index event) in
        let started = at Started in let returned = at Returned in
        let retry_requested = at Retry_requested in let rejected = at Rejected in
        let failed = at Failed in let cancelled = at Cancelled in let timed_out = at Timed_out in
        let disconnected = at Disconnected in let ownership_lost = at Ownership_lost in
        {started; returned; retry_requested; rejected; failed; cancelled; timed_out; disconnected;
         ownership_lost} in
      let http = events Http in
      let queue = events Queue in
      let level severity = read (2 * lifecycle_keys + level_index severity) in
      let debug = level Debug in let info = level Info in let warn = level Warn in
      let error = level Error in
      {http; queue; debug; info; warn; error}
  end

  let sink write = Callback { owner = Domain.self (); write }
  let rec owned_here = function
    | Callback cb -> cb.owner = Domain.self ()
    | Bounded _ -> true
    | Counted (_, forward) -> owned_here forward
  let logger_with_errors ~on_error sink ~source ~trace ~allow =
    {on_error;sink;source;trace;allow;remaining=Atomic.make 16}
  let logger = logger_with_errors ~on_error:propagate_fatal
  let lifecycle_with_errors ~on_error sink ~source ~trace event =
    ignore (deliver on_error sink {source;trace;event=Lifecycle event;job=None})
  let lifecycle = lifecycle_with_errors ~on_error:propagate_fatal
  let queue_lifecycle sink ~job ~trace event =
    if Int64.compare job 0L <= 0 then invalid_arg "Scoped_log.Adapter.queue_lifecycle";
    ignore (deliver propagate_fatal sink {source=Queue;trace;event=Lifecycle event;job=Some job})
end
