module Log = Framework_core.Scoped_log
module Buffer = Log.Adapter.Buffer

let () =
  assert (Buffer.create ~capacity:0 = None);
  assert (Buffer.create ~capacity:4097 = None);
  let buffer = Option.get (Buffer.create ~capacity:2) in
  let sink = Buffer.sink buffer in
  let trace = Option.get (Framework_core.Trace_id.Adapter.of_bytes (String.make 16 'a')) in
  let logger = Log.Adapter.logger sink ~source:Http ~trace:(Some trace) ~allow:(fun () -> true) in
  assert (Log.emit logger Info Checkpoint = Recorded);
  Log.Adapter.lifecycle sink ~source:Queue ~trace:None Returned;
  assert (Log.emit logger Error Refused = Dropped);
  let batch = Buffer.drain buffer in
  assert (batch.dropped = 1);
  assert (List.map Log.fields batch.records = [
    ["source","http"; "event","application"; "level","info"; "marker","checkpoint";
     Framework_core.Trace_id.log_field trace];
    ["source","queue"; "event","returned"]]);
  let empty = Buffer.drain buffer in
  assert (empty.records = [] && empty.dropped = 0);
  assert (Log.emit logger Warn Deferred = Recorded);
  assert (List.length (Buffer.drain buffer).records = 1)

let () =
  let capacity = 32 and per_domain = 2000 in
  let buffer = Option.get (Buffer.create ~capacity) in
  let sink = Buffer.sink buffer in
  let start = Atomic.make false and finished = Atomic.make 0 in
  let produce () =
    while not (Atomic.get start) do Domain.cpu_relax () done;
    for _ = 1 to per_domain do
      Log.Adapter.lifecycle sink ~source:Queue ~trace:None Started
    done;
    Atomic.incr finished
  in
  let domains = Array.init 3 (fun _ -> Domain.spawn produce) in
  let total = ref 0 in
  let collect () =
    let batch = Buffer.drain buffer in
    let n = List.length batch.records in
    assert (n <= capacity);
    total := !total + n + batch.dropped
  in
  Atomic.set start true;
  while Atomic.get finished < Array.length domains do collect (); Domain.cpu_relax () done;
  Array.iter Domain.join domains;
  collect ();
  assert (!total = Array.length domains * per_domain)

(* Queue job-attempt lifecycle records carry the canonical positive job ID
   after the event. HTTP records keep their fixed fields unchanged. *)
let () =
  let buffer = Option.get (Buffer.create ~capacity:8) in
  let sink = Buffer.sink buffer in
  let trace = Option.get (Framework_core.Trace_id.Adapter.of_bytes (String.make 16 'b')) in
  Log.Adapter.queue_lifecycle sink ~job:42L ~trace:(Some trace) Failed;
  Log.Adapter.queue_lifecycle sink ~job:Int64.max_int ~trace:None Started;
  List.iter (fun job ->
    match Log.Adapter.queue_lifecycle sink ~job ~trace:None Started with
    | () -> failwith "non-positive job accepted"
    | exception Invalid_argument _ -> ()) [0L; -1L; Int64.min_int];
  Log.Adapter.lifecycle sink ~source:Http ~trace:(Some trace) Failed;
  let logger = Log.Adapter.logger sink ~source:Http ~trace:(Some trace) ~allow:(fun () -> true) in
  assert (Log.emit logger Warn Refused = Recorded);
  let batch = Buffer.drain buffer in
  assert (batch.dropped = 0);
  let field = Framework_core.Trace_id.log_field trace in
  assert (List.map Log.fields batch.records = [
    ["source","queue"; "event","failed"; "job","42"; field];
    ["source","queue"; "event","started"; "job","9223372036854775807"];
    ["source","http"; "event","failed"; field];
    ["source","http"; "event","application"; "level","warn"; "marker","refused"; field]])

(* Monitoring counters: fixed keys for every source x lifecycle event and
   every level, saturation at max_int, no lost increments across 3 domains,
   counting before and independent of the forwarded sink, and reset. *)
module Counters = Log.Adapter.Counters

let lifecycles = Log.Adapter.[Started; Returned; Retry_requested; Rejected; Failed; Cancelled;
                              Timed_out; Disconnected; Ownership_lost]
let levels = Log.[Debug; Info; Warn; Error]

let zero_events = {Counters.started = 0; returned = 0; retry_requested = 0; rejected = 0; failed = 0;
                   cancelled = 0; timed_out = 0; disconnected = 0; ownership_lost = 0}
let zero = {Counters.http = zero_events; queue = zero_events; debug = 0; info = 0; warn = 0; error = 0}

let bump (c : Counters.lifecycle_counts) : Log.Adapter.lifecycle -> Counters.lifecycle_counts = function
  | Started -> {c with started = c.started + 1}
  | Returned -> {c with returned = c.returned + 1}
  | Retry_requested -> {c with retry_requested = c.retry_requested + 1}
  | Rejected -> {c with rejected = c.rejected + 1}
  | Failed -> {c with failed = c.failed + 1}
  | Cancelled -> {c with cancelled = c.cancelled + 1}
  | Timed_out -> {c with timed_out = c.timed_out + 1}
  | Disconnected -> {c with disconnected = c.disconnected + 1}
  | Ownership_lost -> {c with ownership_lost = c.ownership_lost + 1}

let expect_one (source : Log.Adapter.source) event : Counters.snapshot = match source with
  | Http -> {zero with http = bump zero_events event}
  | Queue -> {zero with queue = bump zero_events event}

let level_one : Log.level -> Counters.snapshot = function
  | Debug -> {zero with debug = 1} | Info -> {zero with info = 1}
  | Warn -> {zero with warn = 1} | Error -> {zero with error = 1}

let () =
  let counters = Counters.create () in
  assert (Counters.snapshot counters ~reset:false = zero);
  let buffer = Option.get (Buffer.create ~capacity:4096) in
  let sink = Counters.sink counters ~forward:(Buffer.sink buffer) in
  List.iter (fun source -> List.iter (fun event ->
    Log.Adapter.lifecycle sink ~source ~trace:None event;
    assert (Counters.snapshot counters ~reset:true = expect_one source event)) lifecycles)
    Log.Adapter.[Http; Queue];
  List.iter (fun event ->
    Log.Adapter.queue_lifecycle sink ~job:7L ~trace:None event;
    assert (Counters.snapshot counters ~reset:true = expect_one Queue event)) lifecycles;
  let logger = Log.Adapter.logger sink ~source:Queue ~trace:None ~allow:(fun () -> true) in
  List.iter (fun level ->
    assert (Log.emit logger level Checkpoint = Recorded);
    assert (Counters.snapshot counters ~reset:true = level_one level)) levels;
  (* The forwarded records are unchanged and in order. *)
  let batch = Buffer.drain buffer in
  assert (batch.dropped = 0 && List.length batch.records = 2 * 9 + 9 + 4);
  (* A full buffer drops; the counters still count the event. *)
  let small = Option.get (Buffer.create ~capacity:1) in
  let full = Counters.sink counters ~forward:(Buffer.sink small) in
  Log.Adapter.lifecycle full ~source:Http ~trace:None Started;
  Log.Adapter.lifecycle full ~source:Http ~trace:None Failed;
  Log.Adapter.queue_lifecycle full ~job:1L ~trace:None Failed;
  let batch = Buffer.drain small in
  assert (List.length batch.records = 1 && batch.dropped = 2);
  let snapshot = Counters.snapshot counters ~reset:false in
  assert (snapshot = {zero with http = {zero_events with started = 1; failed = 1};
                                queue = {zero_events with failed = 1}});
  assert (Counters.snapshot counters ~reset:true = snapshot);
  assert (Counters.snapshot counters ~reset:false = zero)

(* Counting runs before the forwarded sink and does not depend on it: a
   raising or suspending callback drops its record, and the count stays. *)
type _ Effect.t += Probe : unit Effect.t

let () =
  let counters = Counters.create () in
  let seen = ref (-1) in
  let raising = Counters.sink counters ~forward:(Log.Adapter.sink (fun _ ->
    seen := (Counters.snapshot counters ~reset:false).http.failed;
    failwith "fixture callback failure")) in
  Log.Adapter.lifecycle raising ~source:Http ~trace:None Failed;
  assert (!seen = 1);
  let suspending = Counters.sink counters ~forward:(Log.Adapter.sink (fun _ -> Effect.perform Probe)) in
  let logger = Log.Adapter.logger suspending ~source:Http ~trace:None ~allow:(fun () -> true) in
  assert (Log.emit logger Warn Refused = Dropped);
  assert (Counters.snapshot counters ~reset:false = {zero with http = {zero_events with failed = 1}; warn = 1});
  (* Ownership follows the forwarded sink. *)
  assert (Log.Adapter.owned_here raising);
  assert (not (Domain.join (Domain.spawn (fun () -> Log.Adapter.owned_here raising))));
  let buffered = Counters.sink counters ~forward:(Buffer.sink (Option.get (Buffer.create ~capacity:1))) in
  assert (Domain.join (Domain.spawn (fun () -> Log.Adapter.owned_here buffered)))

(* Each key saturates at max_int. *)
let () =
  let counter = Atomic.make (max_int - 2) in
  for _ = 1 to 5 do Counters.increment counter done;
  assert (Atomic.get counter = max_int)

(* Three domains count concurrently while the operator snapshots with reset:
   no increment is lost or counted twice. *)
let () =
  let per_domain = 20000 in
  let counters = Counters.create () in
  let buffer = Option.get (Buffer.create ~capacity:4) in
  let sink = Counters.sink counters ~forward:(Buffer.sink buffer) in
  let start = Atomic.make false and finished = Atomic.make 0 in
  let produce source () =
    while not (Atomic.get start) do Domain.cpu_relax () done;
    for _ = 1 to per_domain do Log.Adapter.lifecycle sink ~source ~trace:None Started done;
    Atomic.incr finished in
  let domains = [| Domain.spawn (produce Log.Adapter.Queue); Domain.spawn (produce Log.Adapter.Queue);
                   Domain.spawn (produce Log.Adapter.Http) |] in
  let queue = ref 0 and http = ref 0 in
  let collect () =
    let s = Counters.snapshot counters ~reset:true in
    queue := !queue + s.queue.started; http := !http + s.http.started;
    ignore (Buffer.drain buffer) in
  Atomic.set start true;
  while Atomic.get finished < Array.length domains do collect (); Domain.cpu_relax () done;
  Array.iter Domain.join domains;
  collect ();
  assert (!queue = 2 * per_domain && !http = per_domain);
  assert (Counters.snapshot counters ~reset:false = zero)
