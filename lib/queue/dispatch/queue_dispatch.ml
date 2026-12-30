module F = Eio.Fiber
module P = Eio.Promise
module Mono = Eio.Time.Mono
module W = Queue_worker
module Error = Framework_db.Error

type limits = {slots:int; max_jobs:int; max_seconds:int}
let limits ?(slots=2) ?(max_jobs=100) ?(max_seconds=60) () =
  if slots < 1 || slots > 4 || max_jobs < 1 || max_jobs > 1000 ||
     max_seconds < 1 || max_seconds > 3600 then Error Error.Invalid_config
  else Ok {slots; max_jobs; max_seconds}

type stop_reason =
  | Job_limit | Time_limit | Requested | Database_error | Repair_required | Indeterminate
  | Already_running | Handler_failures
type summary = {
  selected:int; succeeded:int; rejected:int; released:int; terminalized:int;
  lost:int; unknown:int; errors:int; failed:int; stop_reason:stop_reason;
}

(* One classifier decides which handler exceptions end the run: Eio
   cancellation, portable interruption and fatal runtime errors, including
   inside aggregate and finalizer wrappers. Every other exception is ordinary
   and is contained to its job attempt. *)
let rec is_shutdown = function
  | Eio.Cancel.Cancelled _ | Sys.Break | Out_of_memory | Stack_overflow -> true
  | Fun.Finally_raised cause -> is_shutdown cause
  | Eio.Exn.Multiple causes -> List.exists (fun (cause, _) -> is_shutdown cause) causes
  | _ordinary -> false

(* Contained handler failures in one run before admissions stop. *)
let handler_failure_bound = 8

type slot = {
  mutable handler_context : Eio.Cancel.t option;
  mutable heartbeat_context : Eio.Cancel.t option;
  mutable cancelled_for_drain : bool;
}
(* Contained: the handler raised an ordinary exception. Queue_worker.perform
   has already reported Failed and abandoned the lease, so its expiry and the
   existing attempt accounting decide the retry or exhaustion. *)
type slot_result = Handler of (W.execution, Error.t) Result.t | Interrupted | Contained

(* Overlapping bootstrap scopes share the same process handlers. The last
   caller restores both previous dispositions, including on exceptional exit. *)
type signal_scope = {
  stopped : unit P.t; interrupt : Sys.signal_behavior; terminate : Sys.signal_behavior;
  mutable users : int;
}
let signal_lock = Mutex.create ()
let signal_scope = ref None
let with_signals f =
  let scope = Mutex.protect signal_lock (fun () -> match !signal_scope with
    | Some scope -> scope.users <- scope.users + 1; scope
    | None ->
        let stopped, resolver = P.create () in
        let handler = Sys.Signal_handle (fun _ -> ignore (P.try_resolve resolver ())) in
        let interrupt = Sys.signal Sys.sigint handler in
        let terminate = try Sys.signal Sys.sigterm handler with exn ->
          Sys.set_signal Sys.sigint interrupt; raise exn in
        let scope = {stopped; interrupt; terminate; users=1} in
        signal_scope := Some scope; scope) in
  let release () = Mutex.protect signal_lock (fun () ->
    scope.users <- scope.users - 1;
    if scope.users = 0 then (
      Sys.set_signal Sys.sigint scope.interrupt;
      Sys.set_signal Sys.sigterm scope.terminate;
      signal_scope := None)) in
  Fun.protect ~finally:release (fun () -> f scope.stopped)

(* The process guard below serializes access. Retain only the current compiled
   registry and its next probe, including between bounded runs of that registry. *)
let previous_rotation = ref None
let rotation registry =
  match !previous_rotation with
  | Some (previous, cursor) when previous = registry -> cursor
  | _ ->
      let cursor = ref 0 in
      previous_rotation := Some (registry, cursor);
      cursor

let previous_queue_rotation = ref None

let queue_rotation worker =
  Option.map (fun queues ->
    let keys = List.map (fun queue -> queue, W.registered_jobs_in worker queue) queues in
    match !previous_queue_rotation with
    | Some (prior, cursors) when prior = keys -> cursors
    | _ ->
        let cursors = List.map (fun (queue,keys) -> queue, Array.of_list keys, ref 0) keys in
        previous_queue_rotation := Some (keys,cursors);
        cursors) (W.queue_preferences worker)

let dispatch ~clock ~stop limits worker =
  let registry = W.registered_jobs worker in
  let keys = Array.of_list registry and cursor = rotation registry in
  let queues = queue_rotation worker in
  let active = ref [] in
  let changed = Eio.Condition.create () in
  let closed, close = P.create () in
  let reason = ref None in
  let selected = ref 0 and succeeded = ref 0 and rejected = ref 0 and released = ref 0 in
  let terminalized = ref 0 and lost = ref 0 and unknown = ref 0 and errors = ref 0 in
  let failed = ref 0 in
  let stop_admissions reason' =
    (match !reason, reason' with
     | None, _ | _, Indeterminate -> reason := Some reason'
     | Some Indeterminate, _ -> ()
     | _, Repair_required -> reason := Some Repair_required
     | Some Repair_required, _ -> ()
     | _, Database_error -> reason := Some Database_error
     | Some Database_error, _ -> ()
     | _, Handler_failures -> reason := Some Handler_failures
     | Some (Handler_failures | Time_limit | Job_limit | Requested | Already_running),
       (Time_limit | Job_limit | Requested | Already_running) -> ());
    ignore (P.try_resolve close ());
    Eio.Condition.broadcast changed in
  let failure = function
    | Error.Commit_unknown -> incr unknown; stop_admissions Indeterminate
    | _ -> incr errors; stop_admissions Database_error in
  let finish count = function
    | Ok W.Current -> incr count
    | Ok W.Lost -> incr lost
    | Error error -> failure error in
  let cancel = Option.iter (fun context -> Eio.Cancel.cancel context Exit) in
  let began = Mono.now clock in
  let elapsed () = Mtime.Span.to_float_ns (Mtime.span began (Mono.now clock)) *. 1e-9 in
  let admission_open () =
    if P.is_resolved stop then stop_admissions Requested
    else if elapsed () >= float_of_int limits.max_seconds then stop_admissions Time_limit;
    !reason = None in

  let run_slot slot lease =
    let ownership = ref (Ok W.Current) in
    let handler_done, finished = P.create () in
    let heartbeat () =
      let rec pulse () =
        let ready = F.first (fun () -> P.await handler_done; false) (fun () -> Mono.sleep clock 5.; true) in
        if ready && not (P.is_resolved handler_done || slot.cancelled_for_drain) then
          match W.renew lease with
          | Ok W.Current -> pulse ()
          | (Ok W.Lost | Error _) as result ->
              ownership := result;
              (match result with Error Error.Commit_unknown -> stop_admissions Indeterminate
               | Error _ -> stop_admissions Database_error | Ok _ -> ());
              cancel slot.handler_context in
      try Eio.Cancel.sub (fun context ->
        slot.heartbeat_context <- Some context;
        Fun.protect ~finally:(fun () -> slot.heartbeat_context <- None) pulse)
      with Eio.Cancel.Cancelled _ as exn ->
        if not slot.cancelled_for_drain then raise exn in
    let handler_start = Mono.now clock in
    let handler_budget = Int64.to_float Queue_lifecycle.handler_deadline_ms /. 1000. in
    let over_budget () = Mtime.Span.to_float_ns (Mtime.span handler_start (Mono.now clock))
                         >= handler_budget *. 1e9 in
    let outcome : slot_result = Eio.Switch.run (fun sw ->
      Eio.Cancel.sub (fun context ->
        slot.handler_context <- Some context;
        Fun.protect ~finally:(fun () -> slot.handler_context <- None; P.resolve finished ()) (fun () ->
          F.fork ~sw heartbeat;
          try
            match Eio.Time.Timeout.run (Eio.Time.Timeout.seconds clock handler_budget)
                    (fun () -> Ok (W.perform lease)) with
            | Ok (Ok (W.Handled _)) when over_budget () -> Interrupted
            | Ok result ->
                (match result with Error Error.Commit_unknown -> stop_admissions Indeterminate
                 | Error _ -> stop_admissions Database_error | Ok _ -> ());
                Handler result
            | Error `Timeout -> Interrupted
          with
          | Eio.Cancel.Cancelled _ as exn ->
              if slot.cancelled_for_drain || !ownership <> Ok W.Current then Interrupted else raise exn
          | exn when not (is_shutdown exn) -> Contained))) in
    (* Each settled attempt increments exactly one outcome counter. Commit
       uncertainty, database errors and lost ownership take precedence over a
       contained exception, as they do over a returned disposition, so [failed]
       counts only contained attempts whose lease was still current. *)
    if W.outcome_uncertain lease then failure Error.Commit_unknown else
    match outcome, !ownership with
    | Handler (Error Error.Commit_unknown), _ | _, Error Error.Commit_unknown -> failure Error.Commit_unknown
    | Handler (Error error), _ | _, Error error -> failure error
    | _, Ok W.Lost | Handler (Ok W.Ownership_lost), _ -> incr lost
    | Contained, Ok W.Current ->
        incr failed;
        if !failed >= handler_failure_bound then stop_admissions Handler_failures
    | Handler (Ok (W.Handled _)), Ok W.Current when slot.cancelled_for_drain ->
        finish released (W.release lease)
    | Interrupted, Ok W.Current -> finish released (W.release lease)
    | Handler (Ok (W.Handled disposition)), Ok W.Current ->
        match disposition with
        | Queue_bootstrap.Done -> finish succeeded (W.settle lease `Succeeded)
        | Reject -> finish rejected (W.settle lease `Rejected)
        | Retry -> finish released (W.release lease) in

  Eio.Switch.run (fun sw ->
    F.fork_daemon ~sw (fun () ->
      let why = F.first (fun () -> P.await stop; Requested)
          (fun () -> Mono.sleep clock (float_of_int limits.max_seconds); Time_limit) in
      stop_admissions why; `Stop_daemon);
    F.fork_daemon ~sw (fun () ->
      P.await closed;
      Mono.sleep clock 10.;
      List.iter (fun slot ->
        slot.cancelled_for_drain <- true;
        cancel slot.handler_context;
        cancel slot.heartbeat_context) !active;
      `Stop_daemon);
    let launch lease =
      let slot = {handler_context=None;heartbeat_context=None;cancelled_for_drain=false} in
      active := slot :: !active;
      F.fork ~sw (fun () ->
        Fun.protect ~finally:(fun () ->
          W.abandon lease;
          active := List.filter (fun current -> current != slot) !active;
          Eio.Condition.broadcast changed)
          (fun () -> run_slot slot lease)) in
    let idle () = F.first (fun () -> P.await closed) (fun () -> Mono.sleep clock 0.25) in
    let handle = function
      | Error error -> failure error; true
      | Ok W.Empty -> false
      | Ok W.Repair_required ->
          incr selected; incr errors; stop_admissions Repair_required; true
      | Ok W.Terminalized -> incr selected; incr terminalized; true
      | Ok (W.Acquired lease) ->
          incr selected;
          if admission_open () then launch lease else finish released (W.release lease);
          true in
    let rec probe keys cursor remaining claim =
      if remaining = 0 || not (admission_open ()) then false else
      let name, version = keys.(!cursor) in
      cursor := (!cursor + 1) mod Array.length keys;
      handle (claim ~name ~version) || probe keys cursor (remaining - 1) claim in
    let poll () =
      let found = match queues with
        | None -> probe keys cursor (min 4 (Array.length keys)) (W.claim_one worker)
        | Some queues ->
            List.exists (fun (queue,keys,cursor) ->
              probe keys cursor (Array.length keys) (W.claim_one_in worker ~queue)) queues in
      if not found && admission_open () then idle () in
    let rec dispatch () =
      if !selected >= limits.max_jobs then stop_admissions Job_limit;
      if admission_open () then (
        if List.length !active >= limits.slots then Eio.Condition.await_no_mutex changed
        else poll ();
        dispatch ()) in
    dispatch ();
    while !active <> [] do Eio.Condition.await_no_mutex changed done);
  {selected= !selected; succeeded= !succeeded; rejected= !rejected; released= !released;
   terminalized= !terminalized; lost= !lost; unknown= !unknown; errors= !errors;
   failed= !failed; stop_reason=Option.get !reason}

let running = Atomic.make false
let run ~clock ~stop limits worker =
  if Atomic.compare_and_set running false true then
    Fun.protect ~finally:(fun () -> Atomic.set running false)
      (fun () -> dispatch ~clock ~stop limits worker)
  else
    {selected=0; succeeded=0; rejected=0; released=0; terminalized=0; lost=0;
     unknown=0; errors=1; failed=0; stop_reason=Already_running}
