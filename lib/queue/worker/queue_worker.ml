open Framework_db
module B = Queue_bootstrap
module D = Queue_declaration
module L = Queue_lifecycle
module R = Worker_repository
module Execution = Execution_mutex_repository
module Unique = Queue_storage.Unique
module Chain = Queue_storage.Chain
module Job_batch = Queue_storage.Job_batch
module Execution_mutex = struct
  let schema = Execution.schema
  let provision = Execution.provision
end
module Budget = Worker_budget
module W = Postgres.Work
module U = Postgres.Unit_of_work
module Log = Framework_core.Scoped_log.Adapter

let ( let* ) = Result.bind
type adapter = W.access -> job_id:int64 -> operation_id:string -> encoded_payload:string ->
  ((unit -> (unit, Error.t) result), Error.t) result
type registration = Register : 'a D.job * adapter -> registration
type preferences = D.Queue.t list
type t = {pool:Postgres.pool; registry:B.registry; registrations:registration list; read_traces:bool; log_sink:Log.sink option; budgets:Budget.t option; preferences:preferences option}
type lease = {
  worker:t; id:int64; key:string; name:string; version:int64; logical_version:int64; payload:string;
  destination:D.Queue.t option;
  generation:L.generation; chain:bool; batch:bool; execution:Execution.binding option; uniqueness:D.Uniqueness_scope.t option; adapter:adapter; trace:Framework_core.Trace_id.t option;
  handle:B.prepared;
  mutex:Eio.Mutex.t; live:bool Atomic.t; started:bool Atomic.t; uncertain:bool Atomic.t; mutable recorded:bool;
}
type poll = Empty | Terminalized | Repair_required | Acquired of lease
type ownership = Current | Lost
type execution = Handled of B.handler_result | Ownership_lost

let key (Register (job, _)) = D.name job, D.version job
let create_worker ?budgets ?preferences ~log_sink ~read_traces ~pool registry registrations =
  let expected = B.registered_jobs registry in
  let execution_slots = List.filter_map (fun (Register (job,_)) -> D.execution_slot job) registrations in
  if List.length (List.sort_uniq Int.compare execution_slots) <> List.length execution_slots ||
     expected = [] || List.compare_length_with registrations 64 > 0 ||
     List.sort compare (List.map key registrations) <> expected ||
     not (List.for_all (fun (Register (job,_)) -> B.contains registry job) registrations)
  then Error B.Invalid_declaration
  else if not (Option.fold ~none:true ~some:(fun budget -> Budget.matches budget registry) budgets)
  then Error B.Invalid_declaration
  else if Option.is_none preferences &&
          List.exists (fun (Register (job,_)) -> Option.is_some (D.routing job)) registrations
  then Error B.Invalid_declaration
  else Ok {pool; registry; registrations; read_traces; log_sink; budgets; preferences}
let create ~pool = create_worker ?budgets:None ?preferences:None ~log_sink:None ~read_traces:false ~pool
let create_traced ~pool = create_worker ?budgets:None ?preferences:None ~log_sink:None ~read_traces:true ~pool
let create_logged ~sink ~read_traces ~pool = create_worker ?budgets:None ?preferences:None ~log_sink:(Some sink) ~read_traces ~pool
let create_budgeted ~budgets ?sink ?(read_traces=false) ~pool =
  create_worker ~budgets ?preferences:None ~log_sink:sink ~read_traces ~pool
let preferences queues =
  if queues = [] || List.compare_length_with queues 8 > 0 ||
     List.length queues <> List.length (List.sort_uniq compare queues)
  then Error B.Invalid_declaration else Ok queues

let allowed job queue = match D.routing job with
  | None -> queue = D.Queue.default
  | Some routing -> List.mem queue routing.allowed

let preferences_match registry preferences =
  let jobs = B.declarations registry in
  List.for_all (fun queue -> List.exists (fun (B.Declare job) -> allowed job queue) jobs) preferences

let create_routed ~preferences ?budgets ?sink ?(read_traces=false) ~pool registry registrations =
  if preferences_match registry preferences
  then create_worker ?budgets ~preferences ~log_sink:sink ~read_traces ~pool registry registrations
  else Error B.Invalid_declaration

let registered_jobs t = B.registered_jobs t.registry
let queue_preferences worker = worker.preferences
let registered_jobs_in worker queue =
  List.filter_map (function Register (job,_) as registration ->
    if allowed job queue then Some (key registration) else None) worker.registrations |> List.sort compare

let transaction worker f =
  U.run (Postgres.unit_of_work worker.pool) (fun work -> W.with_access ~pool:worker.pool work f)
let lifecycle result = Result.map_error (fun _ -> Error.Invalid_data) result
let optional f = function None -> Ok () | Some value -> f value
let lock_execution access = function
  | None -> Ok None
  | Some binding -> Result.map Option.some (Execution.lock access binding)
let owns_execution locked row =
  Option.fold ~none:true ~some:(fun owner -> Execution.owns owner row.R.id row.state) locked


let hold_unique access row ~logical_version expected_scope =
  Result.map Option.some (Unique.hold access ~job:row.R.id ~name:row.name
    ~version:logical_version ~expected_scope)

let release_terminal access held next =
  match L.phase next with
  | L.Terminal _ -> optional (Unique.release access) held
  | L.Waiting | L.Leased _ -> Ok ()

let change_staged access ~now ~activate (row : R.row) =
  let update = if activate then L.activate else L.stop_staged in
  let* phase = lifecycle (update ~now row.state) in
  R.persist access row phase

let chain_layout access row =
  match D.Storage.decode_version row.R.version with
  | Some (D.Storage.Ordinary,_) ->
      Result.map (fun layout -> layout,None) (Chain.find_layout access ~job:row.id)
  | None when Option.is_some (D.Storage.decode_routed_chain_version row.version) ->
      let* layout,pinned = Chain.find_routed_layout access ~job:row.id in
      let* stored = Queue_storage.Routing.for_job access row.id in
      if stored = pinned then Ok (layout,Some pinned) else Error Error.Invalid_data
  | _ -> Error Error.Invalid_data

let chain_member access row destination =
  let module Key = D.Chain_key in
  match Key.read row.R.key with
  | None -> Error Error.Invalid_data
  | Some (id, position) ->
      let* membership,pinned = chain_layout access row in
      if pinned = destination &&
         (position < membership.member.length ||
          (position = Key.success && membership.on_success) ||
          (position = Key.failure && membership.on_failure))
      then Ok (id,position,membership,pinned) else Error Error.Invalid_data

let advance_chain worker access ~now (id,position,(membership : Chain.layout),pinned) next =
  let module Key = D.Chain_key in
  let length = membership.member.length in
  let change offset ~activate =
    let* operation_id = Option.to_result ~none:Error.Invalid_data (Key.step id offset) in
    let* raw = W.lock access R.by_operation operation_id in
    let* raw = Option.to_result ~none:Error.Invalid_data raw in
    let* row = R.decode raw in
    let* stored,destination = chain_layout access row in
    let registered = List.exists (fun (Register (job,_)) ->
      D.chain_job job && row.name = D.name job && row.version = D.Storage.version job &&
      Option.fold ~none:true ~some:(allowed job) destination) worker.registrations in
    if row.key <> operation_id || stored <> membership ||
       Option.is_some destination <> Option.is_some pinned || not registered
    then Error Error.Invalid_data else change_staged access ~now ~activate row in
  let rec stop offset =
    if offset >= length then Ok () else
    let* () = change offset ~activate:false in
    stop (offset+1) in
  let finalize ~successful =
    let* () = if membership.on_success then change Key.success ~activate:successful else Ok () in
    if membership.on_failure then change Key.failure ~activate:(not successful) else Ok () in
  if position >= Key.max_steps then Ok () else
  match L.phase next with
  | L.Terminal L.Succeeded when position+1 < length -> change (position+1) ~activate:true
  | L.Terminal L.Succeeded -> finalize ~successful:true
  | L.Waiting | L.Leased _ -> Ok ()
  | L.Terminal _ ->
      let* () = stop (position+1) in
      finalize ~successful:false

let batch_destination access header position row =
  match D.Storage.decode_version row.R.version,D.Storage.decode_routed_batch_version row.version with
  | Some (D.Storage.Ordinary,_),None when not (Job_batch.is_routed header) -> Ok None
  | None,Some logical ->
      let* _, (name,version,pinned) = Job_batch.routed_member header position in
      let* stored = Queue_storage.Routing.for_job access row.id in
      if name = row.name && version = logical && stored = pinned
      then Ok (Some pinned) else Error Error.Invalid_data
  | _ -> Error Error.Invalid_data

let load_batch_member access row destination =
  match D.Batch_key.read row.R.key with
  | None -> Error Error.Invalid_data
  | Some (id,position) ->
      let* header = Job_batch.get access id in
      let* header = Option.to_result ~none:Error.Invalid_data header in
      if Job_batch.job header position <> Some row.id ||
         (position >= D.Batch_key.max_members && Job_batch.callback header <> Some position)
      then Error Error.Invalid_data else
      let* pinned = batch_destination access header position row in
      if pinned = destination then Ok (header,position) else Error Error.Invalid_data

let batch_callbacks worker access (header : Job_batch.header) =
  let rec lock selected = function
    | [] -> Ok (List.rev selected)
    | (position,id) :: tail when position >= D.Batch_key.max_members ->
        let* raw = W.lock access R.by_id id in
        let* raw = Option.to_result ~none:Error.Invalid_data raw in
        let* row = R.decode raw in
        let* destination = batch_destination access header position row in
        let registered = List.exists (fun (Register (job,_)) ->
          D.batch_job job && row.name = D.name job && row.version = D.Storage.version job &&
          Option.fold ~none:true ~some:(allowed job) destination)
          worker.registrations in
        if row.id <> id || Some row.key <> D.Batch_key.step header.key position ||
           not (registered && L.is_staged row.state)
        then Error Error.Invalid_data else lock ((position,row)::selected) tail
    | _ :: tail -> lock selected tail in
  lock [] header.jobs

let progress_batch worker access ~now ((expected : Job_batch.header),position) next =
  match L.phase next with
  | L.Terminal terminal when position < expected.members ->
      (* Every mutating path locks its job rows before the shared header. *)
      let* callbacks = batch_callbacks worker access expected in
      let* locked = Job_batch.hold access expected.key in
      let* locked = Option.to_result ~none:Error.Invalid_data locked in
      if not (Job_batch.same_plan expected locked) || Job_batch.pending locked <= 0
      then Error Error.Invalid_data else
      let* updated = Job_batch.settle_member access locked ~successful:(terminal = L.Succeeded) in
      if Job_batch.pending updated <> 0 then Ok () else
      let selected = Job_batch.callback updated in
      let rec finalize = function
        | [] -> Ok ()
        | (slot, (row : R.row)) :: tail ->
            let* () = change_staged access ~now ~activate:(selected = Some slot) row in
            finalize tail in
      finalize callbacks
  | L.Waiting | L.Leased _ | L.Terminal _ -> Ok ()

let claim ?queue worker ~name ~version =
  match List.find_opt (fun entry -> key entry = (name, version)) worker.registrations with
  | None -> Error Error.Invalid_config
  | Some (Register (job, adapter)) ->
      let* destination = match queue, D.routing job with
        | None, None -> Ok None
        | Some queue, None when allowed job queue -> Ok None
        | Some queue, Some _ when allowed job queue -> Ok (Some queue)
        | _ -> Error Error.Invalid_config in
      let logical_version = Int64.of_int version in
      let version = D.Storage.version job in
      let execution = Execution.binding job in
      let apply access row =
        let* locked = lock_execution access execution in
        let chain = D.chain_job job and batch = D.batch_job job in
        let* batch_member = if batch then Result.map Option.some (load_batch_member access row destination) else Ok None in
        let* member = if chain then Result.map Option.some (chain_member access row destination) else Ok None in
        let uniqueness = D.uniqueness_scope job ~payload:row.R.payload in
        let* held =
          if D.unique job then hold_unique access row ~logical_version uniqueness else Ok None in
        let* now = W.wall_now access in
        let* () = optional (fun owner -> Execution.check_clock owner now) locked in
        let terminal next =
          let* () = R.persist access row next in
          let* () = release_terminal access held next in
          let* () = optional (fun member -> advance_chain worker access ~now member next) member in
          let* () = optional (fun member -> progress_batch worker access ~now member next) batch_member in
          let* () = optional (fun owner ->
            if Execution.same_job owner row.R.id then Execution.persist access owner row.R.id next else Ok ()) locked in
          Ok Terminalized in
        if Option.fold ~none:false ~some:(fun owner -> Execution.same_job owner row.R.id &&
             not (Execution.owns owner row.R.id row.state)) locked then Error Error.Invalid_data else
        if Db_time.compare now (L.next row.R.state) < 0 then Error Error.Invalid_data else
        let* claim = lifecycle (L.claim ~now row.state) in
        match claim with
        | L.Ineligible -> Error Error.Invalid_data
        | L.Spent next -> terminal next
        | L.Claimed _ when Option.fold ~none:false ~some:(fun owner -> Execution.busy owner now) locked ->
            (* Another job owns this execution group. The selected queue row
               retains its phase and attempt budget. *)
            Ok Empty
        | L.Claimed (next, generation) ->
            match B.prepare_attempt worker.registry job row.payload with
            | None ->
                let* next = lifecycle (L.quarantine ~now L.Invalid_payload row.state) in
                terminal next
            | Some handle ->
                let* trace =
                  if worker.read_traces then Queue_storage.Trace.find access ~job:row.id else Ok None in
                let* () = R.persist access row next in
                let* () = optional (fun owner -> Execution.persist access owner row.id next) locked in
                Ok (Acquired {worker;id=row.id;key=row.key;name;version;logical_version;
                              payload=row.payload;destination;generation;chain;batch;execution;uniqueness;adapter;trace;handle;mutex=Eio.Mutex.create ();
                              live=Atomic.make true;started=Atomic.make false;uncertain=Atomic.make false;recorded=false}) in
      (* A projection decoder can close the connection. Preserve that specific
         cause across rollback. No write precedes the exact body read. *)
      let invalid_projection = ref false in
      let result = transaction worker (fun access ->
        let* recovery_only = Budget.recovery_only access worker.budgets (name, Int64.to_int logical_version) in
        let* cutoff = W.wall_now access in
        let* selected =
          match destination, recovery_only with
          | None, true -> W.take_first access R.due_held ((name, version), (1L, cutoff))
          | None, false -> W.take_first access R.due ((name, version), (true, cutoff))
          | Some queue, true ->
              W.take_first access R.named_held ((name,version),(D.Queue.to_string queue,(1L,cutoff)))
          | Some queue, false ->
              W.take_first access R.named_waiting ((name,version),(D.Queue.to_string queue,(true,cutoff))) in
        match selected with
        | None -> Ok Empty
        | Some id ->
            match W.lock access R.by_id id with
            | Error Error.Invalid_data as error -> invalid_projection := true; error
            | Error _ as error -> error
            | Ok None -> Ok Repair_required
            | Ok (Some raw) ->
                match R.decode raw with
                | Ok row when row.id = id && row.name = name && row.version = version &&
                              D.accepts_key job row.key ->
                    let* () = optional (fun queue ->
                      let* stored = Queue_storage.Routing.for_job access row.id in
                      if stored = queue then Ok () else Error Error.Invalid_data) destination in
                    apply access row
                | Ok _ | Error _ -> Ok Repair_required) in
      match result with
      | Error Error.Invalid_data when !invalid_projection -> Ok Repair_required
      | other -> other

let inspect_routes registry preferences =
  if not (preferences_match registry preferences) then Error B.Invalid_declaration else
  let jobs = B.declarations registry |> List.filter_map (fun (B.Declare job) ->
    Option.map (fun (routing : D.routing) ->
      `Assoc ["name",`String (D.name job); "version",`Int (D.version job);
              "default",`String (D.Queue.to_string routing.default);
              "destinations",`List (List.map (fun q -> `String (D.Queue.to_string q)) routing.allowed)])
      (D.routing job)) in
  let report : Yojson.Basic.t =
    `Assoc ["schema_version",`Int 1; "kind", `String "postgresql_named_queues";
            "jobs",`List jobs;
            "worker_order",`List (List.map (fun q -> `String (D.Queue.to_string q)) preferences)] in
  Ok report

let claim_one worker ~name ~version =
  match worker.preferences with
  | None -> claim worker ~name ~version
  | Some queues when List.mem D.Queue.default queues -> claim ~queue:D.Queue.default worker ~name ~version
  | Some _ -> Error Error.Invalid_config
let claim_one_in worker ~queue ~name ~version =
  match worker.preferences with
  | Some queues when List.mem queue queues -> claim ~queue worker ~name ~version
  | _ -> Error Error.Invalid_config

let outcome_uncertain lease = Atomic.get lease.uncertain
let abandon lease = Atomic.set lease.live false

let with_owner ?minimum_time lease action apply =
  let entered = ref false in
  match transaction lease.worker (fun access ->
    entered := true;
    let* raw = W.lock access R.by_id lease.id in
    match raw with
    | None -> Ok Lost
    | Some raw ->
        let* row = R.decode raw in
        if row.id <> lease.id || row.key <> lease.key || row.name <> lease.name ||
           row.version <> lease.version then Error Error.Invalid_data else
        let* () = optional (fun queue ->
          let* stored = Queue_storage.Routing.for_job access row.id in
          if stored = queue then Ok () else Error Error.Invalid_data) lease.destination in
        let* locked = lock_execution access lease.execution in
        let* now = W.wall_now access in
        let* () = optional (fun owner -> Execution.check_clock owner now) locked in
        let* () = match minimum_time with
          | Some minimum when Db_time.compare now minimum < 0 -> Error Error.Invalid_data
          | Some _ | None -> Ok () in
        let* outcome = lifecycle (L.act ~generation:lease.generation ~now action row.state) in
        let progress next =
          if lease.chain then
            let* member = chain_member access row lease.destination in
            advance_chain lease.worker access ~now member next
          else if lease.batch then
            let* member = load_batch_member access row lease.destination in
            progress_batch lease.worker access ~now member next
          else Ok () in
        let hold () = match lease.uniqueness with
          | None -> Ok None
          | Some scope -> hold_unique access row ~logical_version:lease.logical_version (Some scope) in
        match outcome with
        | L.Lost -> Ok Lost
        | L.Expired next ->
            let* held = hold () in
            let* () = R.persist access row next in
            let* () = release_terminal access held next in
            let* () = progress next in
            let* () = if owns_execution locked row then
                optional (fun owner -> Execution.persist access owner row.id next) locked
              else Ok () in
            Ok Lost
        | L.Applied _ when not (owns_execution locked row) -> Ok Lost
        | L.Applied next ->
            if row.payload <> lease.payload then Error Error.Invalid_data else
            let* () =
              if lease.batch && Option.is_some lease.destination then
                Result.map (fun _ -> ()) (load_batch_member access row lease.destination)
              else Ok () in
            let* held = hold () in
            let* next = apply access row next in
            let* () = R.persist access row next in
            let* () = release_terminal access held next in
            let* () = progress next in
            let* () = optional (fun owner -> Execution.persist access owner row.id next) locked in
            Ok Current) with
  | result -> result
  | exception (Eio.Cancel.Cancelled _ as exn) ->
      (* Cancellation during pool checkout cannot have submitted a mutation.
         Once the work callback starts, conservatively abandon on interruption. *)
      if !entered then (Atomic.set lease.uncertain true; abandon lease);
      raise exn

let guarded lease ~closing operation =
  Eio.Mutex.lock lease.mutex;
  Fun.protect ~finally:(fun () -> Eio.Mutex.unlock lease.mutex) (fun () ->
    if not (Atomic.get lease.live) then Ok Lost else
    match operation () with
    | Ok Current as result -> if closing then abandon lease; result
    | Error Error.Commit_unknown as result -> Atomic.set lease.uncertain true; abandon lease; result
    | (Ok Lost | Error _) as result -> abandon lease; result
    | exception (Eio.Cancel.Cancelled _ as exn) -> raise exn
    | exception exn -> abandon lease; raise exn)

let change lease ~closing action =
  guarded lease ~closing (fun () ->
    with_owner lease action (fun _ _ next ->
      if action = L.Finish && not lease.recorded then Error Error.Invalid_data else Ok next))
let renew lease = change lease ~closing:false L.Renew
let release lease = change lease ~closing:true L.Retry
let settle lease = function
  | `Succeeded -> change lease ~closing:true L.Finish
  | `Rejected -> change lease ~closing:true L.Reject

let record lease =
  guarded lease ~closing:false (fun () ->
    (* Prepare reads under the held job lock. Check ownership after any domain
       read wait before issuing the mutation, and again after constraint waits.
       If expiry occurs during a write, the outer unit rolls it back. *)
    let expired_at = ref None in
    let result = with_owner lease L.Record_effect (fun access _ observed ->
      let check state =
        let* now = W.wall_now access in
        let* outcome = lifecycle (L.act ~generation:lease.generation ~now L.Record_effect state) in
        match outcome with
        | L.Applied next -> Ok next
        | L.Expired _ -> expired_at := Some now; Error Error.Timeout
        | L.Lost -> Error Error.Invalid_data in
      let* apply = lease.adapter access ~job_id:lease.id ~operation_id:lease.key
          ~encoded_payload:lease.payload in
      let* before_write = check observed in
      let* () = apply () in
      check before_write) in
    match result, !expired_at with
    | Ok Current, _ -> lease.recorded <- true; Ok Current
    | Error Error.Timeout, Some observed ->
        (* Only invalidate the original generation, even if a new owner won the
           lock in the interval. Pass no domain operation to the second unit. *)
        with_owner ~minimum_time:observed lease L.Record_effect
          (fun _ _ _ -> Error Error.Invalid_data)
    | other, _ -> other)

let perform lease =
  if not (Atomic.get lease.live) then Ok Ownership_lost
  else if not (Atomic.compare_and_set lease.started false true) then Error Error.Closed else
  let* ownership = match lease.execution, lease.uniqueness, lease.chain || lease.batch with
    | None, None, false -> Ok Current
    | _ ->
        guarded lease ~closing:false (fun () ->
          with_owner lease L.Record_effect (fun _ _ current -> Ok current)) in
  if ownership = Lost then Ok Ownership_lost else
  let last = ref (Ok Current) in
  let exception Lease_abandoned_before_handler in
  let enter handler =
    let owner = Effect.perform Eio.Private.Effects.Get_context in
    let domain = Domain.self () in
    let open_scope = Atomic.make true in
    let active () = Atomic.get open_scope && Atomic.get lease.live in
    let allow () =
      Domain.self () = domain && active () &&
      (match Effect.perform Eio.Private.Effects.Get_context with
       | current when current == owner -> Eio.Fiber.check (); true
       | _ -> false
       | exception Effect.Unhandled _ -> false) in
    let record () =
      if not (allow ()) then false else
      let result = record lease in
      last := result;
      result = Ok Current in
    let logger = Option.map (fun sink -> Log.logger sink ~source:Queue ~trace:lease.trace ~allow)
      lease.worker.log_sink in
    Fun.protect ~finally:(fun () -> Atomic.set open_scope false) (fun () ->
      if not (active ()) then raise Lease_abandoned_before_handler;
      Eio.Fiber.check ();
      handler ~active ~record ~logger) in
  let report event =
    Option.iter (fun sink -> Log.queue_lifecycle sink ~job:lease.id ~trace:lease.trace event)
      lease.worker.log_sink in
  (* An ordinary exception from this report (only a non-positive job ID, which
     the repository refuses) escapes before the handler without a Failed record.
     The dispatcher contains it and its slot finalizer abandons the lease. *)
  report Started;
  let invoke () =
    match lease.handle ~trace:lease.trace ~enter with
    | disposition ->
        (match !last with
         | Error _ as failure -> failure
         | Ok Lost -> Ok Ownership_lost
         | Ok Current -> if Atomic.get lease.live then Ok (Handled disposition) else Ok Ownership_lost)
    | exception Lease_abandoned_before_handler -> Ok Ownership_lost
    | exception (B.Lifecycle.Provider_failed (B.Lifecycle.Cleanup_failed _) as error) ->
        (* A failed release must not replace the result of a fenced receipt. *)
        let backtrace = Printexc.get_raw_backtrace () in
        (match !last with
         | Error _ as failure -> failure
         | Ok Lost -> Ok Ownership_lost
         | Ok Current when not (Atomic.get lease.live) -> Ok Ownership_lost
         | Ok Current -> Printexc.raise_with_backtrace error backtrace) in
  match invoke () with
  | result ->
      report (match result with
        | Ok (Handled B.Done) -> Returned
        | Ok (Handled B.Retry) -> Retry_requested
        | Ok (Handled B.Reject) -> Rejected
        | Ok Ownership_lost -> Ownership_lost
        | Error _ -> Failed);
      result
  | exception (Eio.Cancel.Cancelled _ as exn) ->
      (* The callback has unwound. Cancellation inside an owned transaction
         already closed the lease in guarded. A quiesced handler cancelled
         outside an effect can still be released using a fresh fencing check. *)
      let backtrace = Printexc.get_raw_backtrace () in
      report Cancelled;
      Printexc.raise_with_backtrace exn backtrace
  | exception exn ->
      let backtrace = Printexc.get_raw_backtrace () in
      abandon lease;
      report Failed;
      Printexc.raise_with_backtrace exn backtrace
