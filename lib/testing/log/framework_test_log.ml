module Log = Framework_core.Scoped_log

type fields = (string * string) list

(* Raised inside the sink callback so the logger reports the record dropped.
   It carries no payload. *)
exception Capture_refused

type capture = {
  slots : fields option array;
  mutable used : int;
  lock : Mutex.t;
  live : bool Atomic.t;
  dropped : int Atomic.t;
}

let rec count_drop counter =
  let old = Atomic.get counter in
  if old < max_int && not (Atomic.compare_and_set counter old (old + 1)) then count_drop counter

(* Nonblocking: one try of the mutex, no effects and no caller code. *)
let offer capture record =
  if not (Atomic.get capture.live) then raise Capture_refused;
  let inserted =
    Mutex.try_lock capture.lock &&
    Fun.protect ~finally:(fun () -> Mutex.unlock capture.lock) (fun () ->
      (* Recheck under the lock so a record cannot land after revocation. *)
      if not (Atomic.get capture.live) || capture.used = Array.length capture.slots then false
      else begin
        capture.slots.(capture.used) <- Some (Log.fields record);
        capture.used <- capture.used + 1;
        true
      end) in
  if not inserted then (
    if Atomic.get capture.live then count_drop capture.dropped;
    raise Capture_refused)

let with_capture ~capacity run =
  if capacity < 1 || capacity > 4096 then Error `Invalid_capacity else
  let capture = {slots = Array.make capacity None; used = 0; lock = Mutex.create ();
                 live = Atomic.make true; dropped = Atomic.make 0} in
  let revoke () = Mutex.protect capture.lock (fun () -> Atomic.set capture.live false) in
  let result = Fun.protect ~finally:revoke (fun () -> run (Log.Adapter.sink (offer capture))) in
  let records = Mutex.protect capture.lock (fun () ->
    List.init capture.used (fun index -> Option.get capture.slots.(index))) in
  Ok (result, (records, Atomic.get capture.dropped))

type event =
  | Lifecycle of Log.Adapter.lifecycle
  | Application of Log.level * Log.marker

type assertion = Missing_record | Event_mismatch | Count_mismatch

let source = function Log.Adapter.Http -> "http" | Queue -> "queue"
let lifecycle = function
  | Log.Adapter.Started -> "started" | Returned -> "returned" | Retry_requested -> "retry_requested"
  | Rejected -> "rejected" | Failed -> "failed" | Cancelled -> "cancelled"
  | Timed_out -> "timed_out" | Disconnected -> "disconnected" | Ownership_lost -> "ownership_lost"
let level = function Log.Debug -> "debug" | Info -> "info" | Warn -> "warn" | Error -> "error"
let marker = function
  | Log.Checkpoint -> "checkpoint" | Completed -> "completed"
  | Deferred -> "deferred" | Refused -> "refused"

(* The source and event fields of a record, without job and trace. *)
let identity fields =
  List.filter (fun (key, _) -> key = "source" || key = "event" || key = "level" || key = "marker") fields

let expected ~source:origin = function
  | Lifecycle point -> ["source", source origin; "event", lifecycle point]
  | Application (severity, point) ->
      ["source", source origin; "event", "application"; "level", level severity; "marker", marker point]

let expect_event records ~at ~source event =
  match if at < 0 then None else List.nth_opt records at with
  | None -> Error Missing_record
  | Some fields -> if identity fields = expected ~source event then Ok () else Error Event_mismatch

let expect_count records ~source event count =
  let wanted = expected ~source event in
  let actual = List.length (List.filter (fun fields -> identity fields = wanted) records) in
  if actual = count then Ok () else Error Count_mismatch
