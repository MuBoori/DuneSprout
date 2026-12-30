open Framework_db
module W = Postgres.Work
module Storage = Queue_repository
module D = Queue_declaration
module L = Queue_lifecycle

type evidence = {
  job_id : int64;
  encoded_mode : string;
  requested_delay_ms : int64;
  pruned_job_id : int64 option;
  receipt_present : bool;
}
type adapter = {
  lookup : Framework_db.Postgres.Work.access -> operation_id:string ->
    (evidence option, Framework_db.Error.t) result;
  record : Framework_db.Postgres.Work.access -> operation_id:string -> job_id:int64 ->
    encoded_mode:string -> delay_ms:int64 -> (unit, Framework_db.Error.t) result;
}
type outcome =
  | Committed of {phase : Queue_lifecycle.phase; receipt_present : bool}
  | Committed_pruned of {receipt_present : bool}
  | Not_observed | Conflict | Indeterminate | Invalid | Full | Commit_unknown | Unavailable

type submission = Active_duplicate | Submission of outcome

type routed_evidence = { evidence:evidence; job_name:string; job_version:int; destination:D.Queue.t }

type routed_adapter = {
  lookup_routed : W.access -> operation_id:string -> (routed_evidence option, Error.t) result;
  record_routed : W.access -> operation_id:string -> job_id:int64 ->
    encoded_mode:string -> delay_ms:int64 -> job_name:string -> job_version:int ->
    destination:D.Queue.t -> (unit, Error.t) result;
}

type persistence = Ordinary of adapter | Routed of D.Queue.t * routed_adapter
type 'a t = {pool : Postgres.pool; job : 'a D.job; persistence : persistence; witness : unit ref}
let ( let* ) = Result.bind

let bind ~pool registry job adapter =
  let* destination = Queue_bootstrap.standalone_destination registry job in
  match destination with
  | None -> Ok {pool;job;persistence=Ordinary adapter;witness=ref ()}
  | Some _ -> Error Queue_bootstrap.Invalid_declaration

let bind_routed ?destination ~pool registry job adapter =
  let* route = Queue_bootstrap.standalone_destination ?destination registry job in
  match route with
  | Some queue -> Ok {pool;job;persistence=Routed (queue,adapter);witness=ref ()}
  | None -> Error Queue_bootstrap.Invalid_declaration

let routing_schema = Queue_storage.Routing.install
let destination t = match t.persistence with
  | Ordinary _ -> None
  | Routed (queue, _) -> Some queue

let routed_identity t =
  Option.map (fun queue -> D.name t.job,D.version t.job,queue) (destination t)

let lookup_intent t access ~operation_id =
  match t.persistence with
  | Ordinary adapter ->
      Result.map (Option.map (fun item -> item,None)) (adapter.lookup access ~operation_id)
  | Routed (_, adapter) ->
      Result.map (Option.map (fun {evidence;job_name;job_version;destination} ->
        evidence,Some (job_name,job_version,destination))) (adapter.lookup_routed access ~operation_id)

let record_intent t access ~operation_id ~job_id ~encoded_mode ~delay_ms =
  match t.persistence with
  | Ordinary adapter -> adapter.record access ~operation_id ~job_id ~encoded_mode ~delay_ms
  | Routed (destination,adapter) ->
      adapter.record_routed access ~operation_id ~job_id ~encoded_mode ~delay_ms
        ~job_name:(D.name t.job) ~job_version:(D.version t.job) ~destination

let route_matches t access row retained =
  match D.routing t.job, retained with
  | None, None -> Ok true
  | Some routing, Some (name,version,queue)
    when name = D.name t.job && version = D.version t.job && List.mem queue routing.allowed ->
      Result.map ((=) queue) (Queue_storage.Routing.for_job access row.Storage.id)
  | _ -> Ok false

let valid_key = D.is_submission_key

let valid_delay = D.valid_delay

let valid_request = D.valid_submission_request

let consistent_live row item job =
  let state = row.Storage.lifecycle in
  let shape = match L.phase state with
    | L.Waiting when L.attempt state = None ->
        String.equal row.payload item.encoded_mode && not item.receipt_present &&
        Int64.sub (Db_time.to_epoch_ms (L.next state)) (Db_time.to_epoch_ms (L.floor state)) =
          item.requested_delay_ms
    | L.Waiting | L.Leased _ -> String.equal row.payload item.encoded_mode
    | L.Terminal L.Succeeded -> row.payload = "" && item.receipt_present
    | L.Terminal _ -> row.payload = "" in
  row.id = item.job_id && item.pruned_job_id = None &&
  row.name = D.name job && row.version = D.Storage.version job && shape

let observe t work ~operation_id ~payload ~delay_ms ~physical =
  let join f = W.with_access ~pool:t.pool work f in
  let* job = join (fun a -> Storage.lookup a operation_id) in
  let* item = join (fun a -> lookup_intent t a ~operation_id) in
  match job, item with
  | None, None -> Ok Not_observed
  | Some _, None -> Ok Indeterminate
  | _, Some (item,_) when item.job_id <= 0L || not (valid_delay item.requested_delay_ms) ||
                        D.Codec.decode (D.codec t.job) item.encoded_mode = None -> Ok Indeterminate
  | _, Some (item,retained) ->
      let match_intent outcome =
        if not (Option.fold ~none:true ~some:(fun (name,version,_) -> D.valid_identity ~name ~version) retained)
        then Indeterminate
        else if String.equal payload item.encoded_mode && delay_ms = item.requested_delay_ms &&
           retained = routed_identity t
        then outcome else Conflict in
      match job with
      | Some row when physical > 0L && consistent_live row item t.job ->
          let* coherent_route = join (fun access -> route_matches t access row retained) in
          if not coherent_route then Ok Indeterminate else
          let phase = L.phase row.lifecycle in
          let* () = match phase with
            | L.Waiting | L.Leased _ when D.unique t.job ->
                (match D.uniqueness_scope t.job ~payload:row.payload with
                 | None -> Error Error.Invalid_data
                 | Some scope ->
                     let* _ = join (fun access -> Queue_storage.Unique.hold access ~job:row.id
                       ~name:row.name ~version:(Int64.of_int (D.version t.job)) ~expected_scope:(Some scope)) in
                     Ok ())
            | _ -> Ok () in
          Ok (match_intent (Committed {phase; receipt_present = item.receipt_present}))
      | None when item.pruned_job_id = Some item.job_id ->
          let* leftover = join (fun a -> W.find_opt a Storage.by_id item.job_id) in
          if Option.is_some leftover then Ok Indeterminate
          else Ok (match_intent (Committed_pruned {receipt_present = item.receipt_present}))
      | _ -> Ok Indeterminate

let attach_trace access ~job trace =
  match trace with
  | None -> Ok ()
  | Some id -> Queue_storage.Trace.attach access ~job id

(* The gate is held by the work throughout this sequence. *)
let insert_fresh ?trace t work ~operation_id ~payload ~delay_ms ~physical ~floor =
  let join f = W.with_access ~pool:t.pool work f in
  let name = D.name t.job and version = Int64.of_int (D.version t.job) in
  let scope = D.uniqueness_scope t.job ~payload in
  let* occupied = match scope with
    | Some scope -> join (fun access -> Queue_storage.Unique.owner access ~name ~version scope)
    | None when D.unique t.job -> Error Error.Invalid_data
    | None -> Ok None in
  if Option.is_some occupied then Ok None
  else if physical = Storage.capacity then Error Error.Busy else
  let* now = join W.wall_now in
  if Db_time.compare now floor < 0 then Error Error.Invalid_data else
  let* next = if delay_ms = 0L then Ok now else
    let* delay = Db_time.span_ms delay_ms in Db_time.add now delay in
  let* job_id = join (fun a -> Storage.create ?destination:(destination t) a ~operation_id ~job:t.job
                        ~payload ~floor:now ~next) in
  let* () = match scope with
    | None -> Ok ()
    | Some scope -> join (fun access -> Queue_storage.Unique.attach access ~job:job_id ~name ~version scope) in
  let* () = join (fun access -> attach_trace access ~job:job_id trace) in
  let* () = join (fun a -> Storage.Gate.charge a ~physical ~added:1L now) in
  let* () = join (fun a -> record_intent t a ~operation_id ~job_id ~encoded_mode:payload ~delay_ms) in
  Ok (Some job_id)

(* A batch owns its complete fan-out. A fresh, independent queue admission
   inside a callback would read or charge the gate behind the outer decision.
   Fiber-local scope is inherited by child fibers. Revocation only touches
   the originating work's atomic rollback veto. *)
type scope_kind = Single | Batch_scope
type scope = {kind : scope_kind; active : bool Atomic.t; veto : unit -> unit}
let current_scope : scope Eio.Fiber.key = Eio.Fiber.create_key ()
let within_scope kind work f =
  match Eio.Fiber.get current_scope with
  | Some outer when Atomic.get outer.active && (kind = Batch_scope || outer.kind = Batch_scope) ->
      outer.veto (); Error Error.Nested_transaction
  | _ ->
      let scope = {kind; active=Atomic.make true; veto=W.rollback_veto work} in
      Fun.protect ~finally:(fun () -> Atomic.set scope.active false)
        (fun () -> Eio.Fiber.with_binding current_scope scope f)

let nested_in_batch () =
  match Eio.Fiber.get current_scope with
  | Some {kind=Batch_scope; active; veto} when Atomic.get active -> veto (); true
  | _ -> false
  | exception Effect.Unhandled _ -> false (* A foreign domain can have no Eio fiber. *)

let run ?trace ~submit t ~operation_id value ~delay_ms =
  if not (valid_request ~operation_id ~delay_ms) then Submission Invalid else
  match D.Codec.encode (D.codec t.job) value with
  | None -> Submission Invalid
  | Some _ when nested_in_batch () -> Submission (if submit then Unavailable else Indeterminate)
  | Some payload ->
      let full = ref false in
      let result = Postgres.Unit_of_work.run (Postgres.unit_of_work t.pool) (fun work ->
        within_scope Single work (fun () ->
          let join f = W.with_access ~pool:t.pool work f in
          let* physical, floor = join Storage.Gate.acquire in
          let* outcome = observe t work ~operation_id ~payload ~delay_ms ~physical in
          match outcome with
          | Not_observed when submit ->
              full := physical = Storage.capacity;
              let* result = insert_fresh ?trace t work ~operation_id ~payload ~delay_ms ~physical ~floor in
              Ok (match result with
                | Some _ -> Submission (Committed {phase=L.Waiting; receipt_present=false})
                | None -> Active_duplicate)
          | observed -> Ok (Submission observed))) in
      match result with
      | Ok observed -> observed
      | Error Error.Commit_unknown when submit -> Submission Commit_unknown
      | Error Error.Busy when !full -> Submission Full
      | Error Error.Invalid_data -> Submission Indeterminate
      | Error _ -> Submission (if submit then Unavailable else Indeterminate)

let ordinary = function Active_duplicate -> Conflict | Submission outcome -> outcome
let submit_with_uniqueness t = run ~submit:true t
let submitter t =
  let submit ~operation_id value ~delay_ms : Queue_submission.outcome =
    match submit_with_uniqueness t ~operation_id value ~delay_ms with
    | Active_duplicate -> Active_duplicate
    | Submission (Committed _ | Committed_pruned _) -> Accepted
    | Submission Conflict -> Conflict
    | Submission Invalid -> Invalid
    | Submission Full -> Full
    | Submission Commit_unknown -> Commit_unknown
    | Submission (Not_observed | Indeterminate) -> Indeterminate
    | Submission Unavailable -> Unavailable in
  Queue_submission_capability.issue submit

let submit_traced_with_uniqueness ~trace t = run ~trace ~submit:true t
let submit t ~operation_id value ~delay_ms =
  ordinary (submit_with_uniqueness t ~operation_id value ~delay_ms)
let submit_traced ~trace t ~operation_id value ~delay_ms =
  ordinary (submit_traced_with_uniqueness ~trace t ~operation_id value ~delay_ms)
let status t ~operation_id value ~delay_ms =
  ordinary (run ~submit:false t ~operation_id value ~delay_ms)

type operation_id = string
type delay = int64
type job_id = int64
type admission = {
  producer_witness : unit ref;
  work : Postgres.Unit_of_work.t;
  mutable open_scope : bool;
  mutable used : bool;
  veto_origin : unit -> unit;
}

let operation_id key = if valid_key key then Ok key else Error Error.Invalid_data
let delay delay_ms = if valid_delay delay_ms then Ok delay_ms else Error Error.Invalid_data
let job_id_to_int64 id = id

let with_admission t ~work f = W.guard ~pool:t.pool work (fun () -> within_scope Single work (fun () ->
  let* _gate = W.with_access ~pool:t.pool work Storage.Gate.acquire in
  let admission = {producer_witness=t.witness; work; open_scope=true; used=false;
                   veto_origin=W.rollback_veto work} in
  Fun.protect ~finally:(fun () -> admission.open_scope <- false) (fun () ->
    let* value = f admission in
    if admission.used then Ok value
    else Error Error.Rollback_only)))

let enqueue_with_trace ?trace t admission ~work operation_id ~delay:delay_ms value =
  match W.guard ~pool:t.pool work (fun () ->
    if work != admission.work || admission.producer_witness != t.witness then Error Error.Closed
    else if not admission.open_scope then Error Error.Closed
    else if admission.used then Error Error.Conflict
    else begin
      admission.used <- true;
      match D.Codec.encode (D.codec t.job) value with
      | None -> Error Error.Invalid_data
      | Some payload ->
          (* A nested admission may already have charged this transaction's
             locked gate. Re-read the current count before reserving a slot. *)
          let* physical, floor = W.with_access ~pool:t.pool work Storage.Gate.acquire in
          let* outcome = observe t work ~operation_id ~payload ~delay_ms ~physical in
          match outcome with
          | Not_observed ->
              let* result = insert_fresh ?trace t work ~operation_id ~payload ~delay_ms ~physical ~floor in
              Option.to_result ~none:Error.Conflict result
          | Committed _ | Committed_pruned _ | Conflict -> Error Error.Conflict
          | Indeterminate | Invalid | Full | Commit_unknown | Unavailable -> Error Error.Invalid_data
    end) with
  | Ok _ as result -> result
  | Error _ as result -> admission.veto_origin (); result
  | exception exn -> admission.veto_origin (); raise exn

let enqueue t = enqueue_with_trace t
let enqueue_traced ~trace t = enqueue_with_trace ~trace t

let retry_exhausted t admission ~work ~source_job_id ~source_operation ~replacement =
  let retry () =
    if work != admission.work || admission.producer_witness != t.witness || not admission.open_scope
    then Error Error.Closed
    else if admission.used then Error Error.Conflict
    else if source_job_id <= 0L || source_operation = replacement then Error Error.Invalid_data
    else
      let join f = W.with_access ~pool:t.pool work f in
      let* source = join (fun access -> Storage.lookup access source_operation) in
      let* item = join (fun access -> lookup_intent t access ~operation_id:source_operation) in
      match source,item with
      | Some row, Some (item,retained) when retained = routed_identity t && row.id = source_job_id && L.phase row.lifecycle = L.Terminal L.Exhausted &&
          not item.receipt_present && valid_delay item.requested_delay_ms && consistent_live row item t.job ->
          let* coherent_route = join (fun access -> route_matches t access row retained) in
          if not coherent_route then Error Error.Invalid_data else
          let* value = Option.to_result ~none:Error.Invalid_data (D.Codec.decode (D.codec t.job) item.encoded_mode) in
          enqueue t admission ~work replacement ~delay:0L value
      | _ -> Error Error.Conflict in
  match W.guard ~pool:t.pool work retry with
  | Ok _ as success -> success
  | Error _ as failure -> admission.veto_origin (); failure
  | exception exn -> admission.veto_origin (); raise exn

module Batch = struct
  type delivery = Delivery : 'a D.job * 'a -> delivery
  type entry = Entry : int * 'a D.job * string -> entry
  type plan = {registry : Queue_bootstrap.registry; entries : entry list}
  type present = {
    slot : int; key : D.delivery_key; job_id : int64; name : string; version : int64;
    payload : string; lifecycle : L.t;
  }
  type inserted = {slot : int; key : D.delivery_key; job_id : int64}
  type 'a decision = Observe of 'a | Append of plan * (inserted list -> ('a, Error.t) result)
  type error = Full | Database of Error.t

  let plan registry deliveries =
    let rec encode slots entries = function
      | [] -> Ok {registry; entries=List.sort (fun (Entry (l,_,_)) (Entry (r,_,_)) -> Int.compare l r) entries}
      | Delivery (job, value) :: rest ->
          match D.delivery_slot job with
          | Some slot when not (List.mem slot slots) && Queue_bootstrap.contains registry job ->
              (match D.Codec.encode (D.codec job) value with
               | None -> Error Error.Invalid_data
               | Some payload -> encode (slot :: slots) (Entry (slot, job, payload) :: entries) rest)
          | _ -> Error Error.Invalid_data in
    if deliveries = [] || List.compare_length_with deliveries 8 > 0 then Error Error.Invalid_data
    else encode [] [] deliveries

  let key_for occurrence slot = match D.make_delivery_key occurrence ~slot with
    | Some key -> Ok key | None -> Error Error.Invalid_data

  let read_jobs access occurrence =
    let rec scan slot found =
      if slot = 8 then Ok (List.rev found) else
      let* key = key_for occurrence slot in
      let* row = Storage.lookup access (D.delivery_key_text key) in
      match row with
      | None -> scan (slot + 1) found
      | Some row ->
          let job = {slot; key; job_id=row.id; name=row.name; version=row.version;
                     payload=row.payload; lifecycle=row.lifecycle} in
          scan (slot + 1) (job :: found) in
    scan 0 []

  let insert_jobs access ~trace occurrence now entries =
    let rec insert added = function
      | [] -> Ok (List.rev added)
      | Entry (slot, job, payload) :: rest ->
          let* key = key_for occurrence slot in
          let* job_id = Storage.create access ~operation_id:(D.delivery_key_text key)
              ~job ~payload ~floor:now ~next:now in
          let* () = attach_trace access ~job:job_id trace in
          insert ({slot; key; job_id} :: added) rest in
    insert [] entries

  let run_with_trace ~trace ~pool ~work ~registry ~occurrence ~prepare ~decide =
    let full = ref false in
    let join f = W.with_access ~pool work f in
    let result = W.guard ~pool work (fun () -> within_scope Batch_scope work (fun () ->
      let* physical, floor = join Storage.Gate.acquire in
      let* prepared = prepare () in
      let* present = join (fun a -> read_jobs a occurrence) in
      if Int64.of_int (List.length present) > physical then Error Error.Invalid_data else
      let* now = join W.wall_now in
      if Db_time.compare now floor < 0 then Error Error.Invalid_data else
      let* action = decide prepared present in
      match action with
      | Observe value -> Ok value
      | Append (plan, record) ->
          if plan.registry != registry || present <> [] then Error Error.Invalid_data else
          let added = Int64.of_int (List.length plan.entries) in
          if Int64.add physical added > Storage.capacity then (full := true; Error Error.Busy)
          else
            let* inserted = join (fun a -> insert_jobs a ~trace occurrence now plan.entries) in
            let* () = join (fun a -> Storage.Gate.charge a ~physical ~added now) in
            record inserted)) in
    match result with
    | Ok _ as ok -> ok
    | Error Error.Busy when !full -> Error Full
    | Error e -> Error (Database e)

  let run ~pool = run_with_trace ~trace:None ~pool
  let run_traced ~trace ~pool = run_with_trace ~trace:(Some trace) ~pool
end

module Chain = struct
  module Key = D.Chain_key
  module Membership = Queue_storage.Chain
  module S = Queue_chain_submission
  module Planner = Queue_bootstrap.Chain
  open Planner
  type step = S.step = Step : 'a D.job * 'a -> step
  type routed_step = S.Routed.step
  type plan = Planner.plan
  type routed_plan = plan
  type routed_job_evidence = routed_evidence
  type routed_evidence = {intent:routed_job_evidence; plan_digest:string}
  type routed_adapter = {
    lookup:W.access -> operation_id:string -> (routed_evidence option,Error.t) result;
    record:W.access -> operation_id:string -> job_id:int64 -> encoded_mode:string ->
      job_name:string -> job_version:int -> destination:D.Queue.t -> plan_digest:string ->
      (unit, Error.t) result;
  }
  type phase = Dormant | Waiting | Leased | Succeeded | Failed of L.terminal | Stopped |
    Pruned of {receipt_present:bool}
  type outcome =
    | Observed of phase list | Not_observed | Retired | Conflict | Full
    | Commit_unknown | Indeterminate | Unavailable
  type canceller = {
    pool:Postgres.pool;
    lookup:W.access -> operation_id:string -> ((evidence * routed_evidence option) option,Error.t) result;
  }
  type routed_canceller = canceller
  type cancellation_outcome = Cancelled | In_flight | Receipt_present | Unchanged of outcome
  type observation = {chain:outcome; on_success:phase option; on_failure:phase option}
  type retained = {position:int; row:Storage.row; view:phase; receipt_present:bool}

  let plan_with_callbacks registry ?on_success ?on_failure steps =
    Result.map_error (fun _ -> Error.Invalid_data)
      (Planner.plan_with_callbacks registry ?on_success ?on_failure steps)

  let plan registry steps = plan_with_callbacks registry steps

  let plan_routed registry ?default ?on_success ?on_failure steps =
    Result.map_error (fun _ -> Error.Invalid_data)
      (Planner.plan_routed registry ?default ?on_success ?on_failure steps)

  let entries plan =
    List.mapi (fun i step -> i,step) plan.steps @
    List.filter_map Fun.id [Option.map (fun step -> Key.success,step) plan.success_callback;
                            Option.map (fun step -> Key.failure,step) plan.failure_callback]

  module Catalog = struct
    type registration = {name:string; version:int; plan:plan}
    type t = {registry:Queue_bootstrap.registry; registrations:registration list}
    type description = {
      name:string;
      version:int;
      steps:(string * int) list;
      on_success:(string * int) option;
      on_failure:(string * int) option;
    }

    let register ~name ~version plan =
      if D.valid_identity ~name ~version then Ok {name;version;plan}
      else Error Error.Invalid_data

    let register_routed = register

    let key (entry : registration) = entry.name,entry.version

    let create registry registrations =
      if List.compare_length_with registrations 64 > 0 then Error Error.Invalid_data else
      let ordered = List.sort (fun left right -> compare (key left) (key right)) registrations in
      let rec valid prior = function
        | [] -> true
        | entry :: tail ->
            let identity = key entry in
            prior <> Some identity &&
            List.for_all (fun (_,Encoded (job,_,_)) ->
              Queue_bootstrap.contains registry job) (entries entry.plan) &&
            valid (Some identity) tail in
      if valid None ordered then Ok {registry;registrations=ordered}
      else Error Error.Invalid_data

    let belongs_to registry catalog = catalog.registry == registry

    let find_cohort catalog ~routed ~name ~version =
      List.find_map (fun entry ->
        if key entry = (name,version) && Option.is_some entry.plan.routing = routed
        then Some entry.plan else None) catalog.registrations

    let find catalog = find_cohort catalog ~routed:false
    let find_routed catalog = find_cohort catalog ~routed:true

    let descriptions catalog =
      let identity (Encoded (job,_,_)) = D.name job,D.version job in
      List.filter_map (fun (entry : registration) ->
        if Option.is_some entry.plan.routing then None else
        Some {name=entry.name;version=entry.version;steps=List.map identity entry.plan.steps;
              on_success=Option.map identity entry.plan.success_callback;
              on_failure=Option.map identity entry.plan.failure_callback}) catalog.registrations

    type routed_description = {
      routed_name:string;
      routed_version:int;
      default:D.Queue.t option;
      routed_steps:(string * int * D.Queue.t) list;
      success:(string * int * D.Queue.t) option;
      failure:(string * int * D.Queue.t) option;
    }

    let routed_descriptions catalog =
      let identity (Encoded (job,_,queue)) = Option.map (fun q -> D.name job,D.version job,q) queue in
      List.filter_map (fun (entry : registration) ->
        Option.map (fun (routing : routing) ->
          {routed_name=entry.name;routed_version=entry.version;default=routing.default;
           routed_steps=List.filter_map identity entry.plan.steps;
           success=Option.bind entry.plan.success_callback identity;
           failure=Option.bind entry.plan.failure_callback identity}) entry.plan.routing) catalog.registrations
  end

  let identity plan entries =
    if Option.is_some plan.routing then
      let field value = Printf.sprintf "%d:%s" (String.length value) value in
      let chain_default = Option.bind plan.routing (fun routing -> routing.default) in
      let item (position,Encoded (job,payload,destination)) =
        let destination = Option.fold ~none:"" ~some:D.Queue.to_string destination in
        Printf.sprintf "%d:" position ^ field (D.name job) ^
          field (string_of_int (D.version job)) ^ field payload ^ field destination in
      let default = Option.fold ~none:"" ~some:D.Queue.to_string chain_default in
      let encoded = "framework-routed-chain-v1:" ^ field default ^
        String.concat "" (List.map item entries) in
      Digestif.SHA256.(to_hex (digest_string encoded))
    else if plan.success_callback = None && plan.failure_callback = None then
      (* The step-only representation is part of stored v1 membership. *)
      List.map (fun (Encoded (job,payload,_)) ->
        let name = D.name job in
        Printf.sprintf "%d:%s:%d:%d:%s" (String.length name) name (D.version job)
          (String.length payload) payload) plan.steps
      |> String.concat ";"
    else
      (* Each record has a fixed six-character header for position, lengths,
         and version. Names and payloads retain their exact bytes. Ten maximum
         records and the format prefix require at most 1023 bytes. *)
      let alphabet = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_" in
      let digit n = alphabet.[n land 63] in
      let encode (position,Encoded (job,payload,_)) =
        let name = D.name job and version = D.version job in
        let header = String.init 6 (function
          | 0 -> digit position
          | 1 -> digit (String.length name - 1)
          | 2 -> digit (String.length payload - 1)
          | 3 -> digit (version lsr 12)
          | 4 -> digit (version lsr 6)
          | _ -> digit version) in
        header ^ name ^ payload in
      "c1:" ^ String.concat "" (List.map encode entries)

  let operation_id id index = Option.to_result ~none:Error.Invalid_data (Key.step id index)

  let phase state =
    if L.is_staged state then Dormant
    else if L.is_stopped state then Stopped else
    match L.phase state with
    | L.Waiting -> Waiting
    | L.Leased _ -> Leased
    | L.Terminal L.Succeeded -> Succeeded
    | L.Terminal terminal -> Failed terminal

  let rec consistent = function
    | [] -> true
    | Succeeded :: tail -> consistent tail
    | (Waiting | Leased) :: tail -> List.for_all ((=) Dormant) tail
    | Failed _ :: tail -> List.for_all ((=) Stopped) tail
    | (Stopped :: _ as tail) -> List.for_all ((=) Stopped) tail
    | (Dormant | Pruned _) :: _ -> false

  let consistent_retention phases =
    let rec prefix ~receipts = function
      | Pruned {receipt_present} :: tail -> prefix ~receipts:(receipts && receipt_present) tail
      | tail -> if receipts then consistent tail else List.for_all ((=) Stopped) tail in
    prefix ~receipts:true phases

  let empty_observation chain = {chain;on_success=None;on_failure=None}

  let consistent_callbacks steps callbacks =
    let dormant = function Dormant -> true | _ -> false in
    let stopped = function Stopped | Pruned {receipt_present=false} -> true | _ -> false in
    let chosen = function Dormant | Stopped -> false | _ -> true in
    let selected flag =
      List.for_all (fun (slot,view) -> if slot = flag then chosen view else stopped view) callbacks in
    if List.exists (function Waiting | Leased | Dormant -> true | _ -> false) steps then
      List.for_all (fun (_,view) -> dormant view) callbacks
    else if List.exists (function Failed _ -> true | _ -> false) steps then selected Key.failure
    else if List.exists ((=) Succeeded) steps &&
            List.for_all (function Succeeded | Pruned {receipt_present=true} -> true | _ -> false) steps
    then selected Key.success
    else if List.for_all (function Pruned _ -> false | _ -> true) steps then
      List.for_all (fun (_,view) -> stopped view) callbacks
    else
      (* Archived steps retain receipt presence, which cannot always establish
         the previous terminal reason. Require at most one possible selection. *)
      List.for_all (fun (_,view) -> not (dormant view)) callbacks &&
      List.length (List.filter (fun (_,view) -> not (stopped view)) callbacks) <= 1

  let consistent_routed_receipts steps callbacks =
    let rec prefix complete = function
      | [] -> true
      | Pruned {receipt_present=true} :: tail -> complete && prefix true tail
      | Pruned {receipt_present=false} :: tail -> prefix false tail
      | _ :: tail -> prefix complete tail in
    let success_selected = function
      | Waiting | Leased | Succeeded | Failed _ | Pruned {receipt_present=true} -> true
      | Dormant | Stopped | Pruned {receipt_present=false} -> false in
    let all_succeeded = function
      | Succeeded | Pruned {receipt_present=true} -> true
      | Waiting | Leased | Failed _ | Dormant | Stopped | Pruned {receipt_present=false} -> false in
    prefix true steps &&
    (not (Option.fold ~none:false ~some:success_selected (List.assoc_opt Key.success callbacks)) ||
     List.for_all all_succeeded steps)

  let legacy_lookup (lookup : W.access -> operation_id:string -> (evidence option,Error.t) result)
      access ~operation_id =
    Result.map (Option.map (fun item -> item,None)) (lookup access ~operation_id)

  let routed_lookup lookup access ~operation_id =
    Result.map (Option.map (fun proof -> proof.intent.evidence,Some proof)) (lookup access ~operation_id)

  let route_agrees ~expected entry proof =
    match entry,proof with
    | Some (Encoded (job,payload,Some queue)),Some proof ->
        proof.plan_digest = expected && proof.intent.job_name = D.name job &&
        proof.intent.job_version = D.version job && proof.intent.destination = queue &&
        proof.intent.evidence.encoded_mode = payload && proof.intent.evidence.requested_delay_ms = 0L
    | _ -> false

  let inspect ?(physical=Storage.capacity) access ~lookup id plan =
    let length = List.length plan.steps in
    let entries = entries plan in
    let expected = identity plan entries in
    let on_success = Option.is_some plan.success_callback and on_failure = Option.is_some plan.failure_callback in
    let rec scan index observed retained =
      if index > Key.failure then
        let observed = List.rev observed in
        let emit chain = Ok (empty_observation chain,List.rev retained) in
        match observed with
        | [] -> emit Not_observed
        | rows when List.for_all (function _,Pruned _ -> true | _ -> false) rows ->
            if plan.routing = None then emit Retired
            else if List.map fst rows <> List.map fst entries then emit Conflict
            else
              let steps,callbacks = List.partition (fun (slot,_) -> slot < Key.max_steps) rows in
              let steps = List.map snd steps in
              if consistent_callbacks steps callbacks && consistent_routed_receipts steps callbacks
              then emit Retired
              else Error Error.Invalid_data
        | rows ->
            let steps,callbacks = List.partition (fun (slot,_) -> slot < Key.max_steps) rows in
            let steps = List.map snd steps in
            if List.map fst rows = List.map fst entries && physical >= Int64.of_int (List.length retained) &&
               consistent_retention steps && consistent_callbacks steps callbacks &&
               (plan.routing = None || consistent_routed_receipts steps callbacks)
            then Ok ({chain=Observed steps;on_success=List.assoc_opt Key.success callbacks;
                      on_failure=List.assoc_opt Key.failure callbacks},List.rev retained)
            else Error Error.Invalid_data
      else
        let* operation_id = operation_id id index in
        let* row = Storage.lookup access operation_id in
        if index >= Key.max_steps && plan.routing = None && not (on_success || on_failure) then
          (* Legacy adapters own only step keys. The queue row alone detects a
             conflicting live callback when all its ordered steps were pruned. *)
          match row with
          | Some _ -> Ok (empty_observation Conflict,[])
          | None -> scan (index+1) observed retained
        else
        let* item = lookup access ~operation_id in
        let entry = List.assoc_opt index entries in
        match entry,row,item with
        | _,None,None -> scan (index+1) observed retained
        | _,None,Some (evidence,proof) when evidence.job_id > 0L &&
                                            evidence.pruned_job_id = Some evidence.job_id ->
            if Option.is_some plan.routing && not (route_agrees ~expected entry proof)
            then Ok (empty_observation Conflict,[]) else
            let* leftover = W.find_opt access Storage.by_id evidence.job_id in
            if Option.is_some leftover then Error Error.Invalid_data else
            scan (index+1) ((index,Pruned {receipt_present=evidence.receipt_present}) :: observed) retained
        | Some (Encoded (job,payload,destination)),Some row,Some (evidence,proof) ->
            if Option.is_some plan.routing && not (route_agrees ~expected entry proof)
            then Ok (empty_observation Conflict,[]) else
            let* metadata = match destination with
              | None -> Membership.find_layout access ~job:row.id
              | Some queue ->
                  let* layout,pinned = Membership.find_routed_layout access ~job:row.id in
                  let* stored = Queue_storage.Routing.for_job access row.id in
                  if pinned = queue && stored = queue then Ok layout else Error Error.Invalid_data in
            if metadata.member.length <> length || metadata.member.plan_identity <> expected ||
               metadata.on_success <> on_success || metadata.on_failure <> on_failure ||
               row.name <> D.name job || row.version <> D.Storage.version job ||
               evidence.encoded_mode <> payload
            then Ok (empty_observation Conflict,[])
            else
              let view = phase row.lifecycle in
              let shape = match view with
                | Dormant -> row.payload = payload && not evidence.receipt_present
                | Waiting -> row.payload = payload &&
                    (L.attempt row.lifecycle <> None || not evidence.receipt_present)
                | Leased -> row.payload = payload
                | Succeeded -> row.payload = "" && evidence.receipt_present
                | Stopped -> row.payload = "" && not evidence.receipt_present
                | Failed _ -> row.payload = ""
                | Pruned _ -> false in
              if shape && row.id = evidence.job_id && evidence.pruned_job_id = None &&
                 evidence.requested_delay_ms = 0L
              then scan (index+1) ((index,view) :: observed)
                  ({position=index;row;view;receipt_present=evidence.receipt_present} :: retained)
              else Error Error.Invalid_data
        | None,Some _,Some _ -> Ok (empty_observation Conflict,[])
        | _ -> Error Error.Invalid_data in
    scan 0 [] []

  let append access record id plan ~trace ~physical ~floor =
    let length = List.length plan.steps in
    let entries = entries plan in
    let plan_identity = identity plan entries in
    let on_success = Option.is_some plan.success_callback and on_failure = Option.is_some plan.failure_callback in
    let added = Int64.of_int (List.length entries) in
    if Int64.add physical added > Storage.capacity then Error Error.Busy else
    let* now = W.wall_now access in
    if Db_time.compare now floor < 0 then Error Error.Invalid_data else
    let rec insert ids = function
      | [] ->
          let* () = Storage.Gate.charge access ~physical ~added now in
          Ok (List.rev ids)
      | (index,(Encoded (job,payload,destination) as member)) :: tail ->
          let* operation_id = operation_id id index in
          let* job_id =
            if index = 0 then Storage.create ?destination access ~operation_id ~job ~payload ~floor:now ~next:now
            else Storage.create_stage ?destination access ~operation_id ~job ~payload ~floor:now in
          let* () = match destination with
            | None -> Membership.attach_with_callbacks access ~job:job_id ~length ~plan_identity
                ~on_success ~on_failure
            | Some destination -> Membership.attach_routed access ~job:job_id ~length
                ~plan_digest:plan_identity ~destination ~on_success ~on_failure in
          let* () = attach_trace access ~job:job_id trace in
          let* () = record access ~operation_id ~job_id ~plan_digest:plan_identity member in
          insert (if index < length then job_id :: ids else ids) tail in
    insert [] entries

  let legacy_record (adapter:adapter) access ~operation_id ~job_id ~plan_digest:_ (Encoded (_,payload,_)) =
    adapter.record access ~operation_id ~job_id ~encoded_mode:payload ~delay_ms:0L

  let routed_record (adapter:routed_adapter) access ~operation_id ~job_id ~plan_digest
      (Encoded (job,payload,destination)) =
    match destination with
    | None -> Error Error.Invalid_data
    | Some destination -> adapter.record access ~operation_id ~job_id ~encoded_mode:payload
          ~job_name:(D.name job) ~job_version:(D.version job) ~destination ~plan_digest

  let enqueue_with_trace ~trace ~pool ~work ~lookup ~record id plan =
    W.guard ~pool work (fun () -> within_scope Batch_scope work (fun () ->
      W.with_access ~pool work (fun access ->
        let* physical,floor = Storage.Gate.acquire access in
        let* known,_ = inspect ~physical access ~lookup id plan in
        match known.chain with
        | Not_observed -> append access record id plan ~trace ~physical ~floor
        | _ -> Error Error.Conflict)))

  let enqueue ~pool ~work ~(adapter:adapter) =
    enqueue_with_trace ~trace:None ~pool ~work ~lookup:(legacy_lookup adapter.lookup) ~record:(legacy_record adapter)
  let enqueue_traced ~trace ~pool ~work ~(adapter:adapter) =
    enqueue_with_trace ~trace:(Some trace) ~pool ~work ~lookup:(legacy_lookup adapter.lookup) ~record:(legacy_record adapter)

  let run ~trace ~pool ~lookup ~record id plan =
    if nested_in_batch () then empty_observation Unavailable else
    let full = ref false in
    let result = Postgres.Unit_of_work.run (Postgres.unit_of_work pool) (fun work ->
      within_scope Batch_scope work (fun () -> W.with_access ~pool work (fun access ->
        let* physical,floor = Storage.Gate.acquire access in
        let* known,_ = inspect ~physical access ~lookup id plan in
        match known.chain,record with
        | Not_observed,Some record ->
            full := Int64.add physical (Int64.of_int (List.length (entries plan))) > Storage.capacity;
            let* _ = append access record id plan ~trace ~physical ~floor in
            let chain = Observed (Waiting :: List.init (List.length plan.steps - 1) (fun _ -> Dormant)) in
            Ok {chain;on_success=Option.map (fun _ -> Dormant) plan.success_callback;
                      on_failure=Option.map (fun _ -> Dormant) plan.failure_callback}
        | _ -> Ok known))) in
    match result with
    | Ok value -> value
    | Error Error.Busy when !full -> empty_observation Full
    | Error Error.Commit_unknown when Option.is_some record -> empty_observation Commit_unknown
    | Error Error.Invalid_data | Error Error.Commit_unknown -> empty_observation Indeterminate
    | Error _ -> empty_observation Unavailable

  let submit_origin trace ~pool ~(adapter:adapter) id plan =
    (run ~trace ~pool ~lookup:(legacy_lookup adapter.lookup) ~record:(Some (legacy_record adapter)) id plan).chain
  let submit ~pool = submit_origin None ~pool
  let submit_traced ~trace ~pool = submit_origin (Some trace) ~pool

  let application_outcome = function
    | Observed _ -> S.Observed | Not_observed -> S.Not_observed | Retired -> S.Retired
    | Conflict -> S.Conflict | Full -> S.Full | Commit_unknown -> S.Commit_unknown
    | Indeterminate -> S.Indeterminate | Unavailable -> S.Unavailable

  let submit_request plan submit (request : _ S.request) =
    match plan ?on_success:request.on_success ?on_failure:request.on_failure request.steps with
    | Error _ -> S.Invalid
    | Ok plan -> application_outcome (submit request.trace request.id plan)

  let submitter ~pool ~adapter registry =
    Queue_submission_capability.bind_group
      (submit_request (plan_with_callbacks registry) (fun trace -> submit_origin trace ~pool ~adapter))
  let status_with_callbacks ~pool ~(adapter:adapter) =
    run ~trace:None ~pool ~lookup:(legacy_lookup adapter.lookup) ~record:None
  let status ~pool ~adapter id plan = (status_with_callbacks ~pool ~adapter id plan).chain

  let cancellation ~pool ~lookup = {pool;lookup=legacy_lookup lookup}

  let cancel authority id plan =
    if nested_in_batch () then Unchanged Unavailable else
    let {pool;lookup} = authority in
    let transaction work = within_scope Batch_scope work (fun () ->
      W.with_access ~pool work (fun access ->
        let* observed,retained = inspect access ~lookup id plan in
        let rec pending = function
          | {view=Succeeded;_} :: tail -> pending tail
          | {position;_} :: _ when position >= Key.max_steps -> []
          | rest -> rest in
        match observed.chain, pending retained with
        | Observed _, {view=Leased;_} :: _ -> Ok In_flight
        | Observed _, {view=Waiting;receipt_present=true;_} :: _ -> Ok Receipt_present
        | Observed _, ({view=Waiting;_} :: _ as remaining) ->
            let* now = W.wall_now access in
            let rec stop = function
              | [] -> Ok Cancelled
              | {row;view;receipt_present=false;_} :: tail ->
                  let* next = match view with
                    | Waiting -> L.stop_waiting ~now row.lifecycle
                        |> Result.map_error (fun _ -> Error.Invalid_data)
                    | Dormant -> L.stop_staged ~now row.lifecycle
                        |> Result.map_error (fun _ -> Error.Invalid_data)
                    | _ -> Error Error.Invalid_data in
                  let* () = Storage.stop_waiting access row next in
                  stop tail
              | _ -> Error Error.Invalid_data in
            stop remaining
        | _ -> Ok (Unchanged observed.chain))) in
    match Postgres.Unit_of_work.run (Postgres.unit_of_work pool) transaction with
    | Ok outcome -> outcome
    | Error Error.Commit_unknown -> Unchanged Commit_unknown
    | Error Error.Invalid_data -> Unchanged Indeterminate
    | Error _ -> Unchanged Unavailable

  module Routed = struct
    type step = routed_step
    type evidence = routed_evidence = {intent:routed_job_evidence; plan_digest:string}
    type adapter = routed_adapter = {
      lookup:W.access -> operation_id:string -> (evidence option, Error.t) result;
      record:W.access -> operation_id:string -> job_id:int64 -> encoded_mode:string ->
        job_name:string -> job_version:int -> destination:D.Queue.t -> plan_digest:string ->
        (unit, Error.t) result;
    }
    type canceller = routed_canceller

    let step = S.Routed.step
    let plan = plan_routed
    let routing_schema = Queue_storage.Routing.chain_install

    let submit ?trace ~pool ~(adapter:adapter) =
      run ~trace ~pool ~lookup:(routed_lookup adapter.lookup) ~record:(Some (routed_record adapter))

    let submitter ~pool ~adapter registry =
      Queue_submission_capability.bind_group (fun (default,request) ->
        submit_request (plan registry ?default)
          (fun trace id plan -> (submit ?trace ~pool ~adapter id plan).chain) request)

    let enqueue ?trace ~pool ~work ~(adapter:adapter) =
      enqueue_with_trace ~trace ~pool ~work ~lookup:(routed_lookup adapter.lookup) ~record:(routed_record adapter)

    let status ~pool ~lookup = run ~trace:None ~pool ~lookup:(routed_lookup lookup) ~record:None
    let cancellation ~pool ~lookup = {pool;lookup=routed_lookup lookup}
    let cancel = cancel
  end

end

module Job_batch = struct
  module Key = D.Batch_key
  module Store = Queue_storage.Job_batch
  module S = Queue_batch_submission
  module Planner = Queue_bootstrap.Job_batch
  type step = S.step = Step : 'a D.job * 'a -> step
  type routed_step = S.Routed.step
  open Planner
  type plan = {members:int; identity:string; steps:encoded list; digest:string option}
  type routed_plan = plan
  type routed_intent = routed_evidence
  type proof = {intent:routed_intent;plan_digest:string;archived:L.archived_phase option}
  type routed_adapter = {
    lookup:W.access -> operation_id:string -> (proof option,Error.t) result;
    record:W.access -> operation_id:string -> job_id:int64 -> encoded_mode:string ->
      job_name:string -> job_version:int -> destination:D.Queue.t -> plan_digest:string ->
      (unit, Error.t) result;
  }
  type callback = Success | Failure
  type progress = {
    pending:int;
    succeeded:int;
    failed:int;
    cancelled:int;
    callback:callback option;
  }
  type outcome =
    | Observed of progress | Not_observed | Retired | Conflict | Full
    | Commit_unknown | Indeterminate | Unavailable
  type authority = {
    pool:Postgres.pool;
    lookup:W.access -> operation_id:string -> ((evidence * proof option) option,Error.t) result;
  }
  type canceller = Cancellation of authority
  type retirer = Retirement of authority
  type cancellation_outcome = Cancelled of progress | In_flight | Receipt_present | Unchanged of outcome
  type retirement_outcome = Deleted | Retention_pending | Retire_unchanged of outcome

  let plan registry ~members ?on_success ?on_failure () =
    let* steps = Result.map_error (fun _ -> Error.Invalid_data)
      (Planner.compile_default registry ~members ?on_success ?on_failure ()) in
    let identity = List.map (fun (Encoded (slot,job,payload,_)) ->
      let name = D.name job in
      Printf.sprintf "%d:%d:%s:%d:%d:%s" slot (String.length name) name (D.version job)
        (String.length payload) payload) steps |> String.concat ";" in
    Ok {members=List.length members;identity;steps;digest=None}

  let routed_plan registry ?default ~members ?on_success ?on_failure () =
    let* steps = Result.map_error (fun _ -> Error.Invalid_data)
      (Planner.compile_routed registry ?default ~members ?on_success ?on_failure ()) in
    let field value = Printf.sprintf "%d:%s" (String.length value) value in
    let item (Encoded (position,job,payload,destination)) =
      let queue = Option.fold ~none:"" ~some:D.Queue.to_string destination in
      Printf.sprintf "%d:" position ^ field (D.name job) ^
        field (string_of_int (D.version job)) ^ field payload ^ field queue in
    let default = Option.fold ~none:"" ~some:D.Queue.to_string default in
    let encoded = "framework-routed-batch-v1:" ^ field default ^
      String.concat "" (List.map item steps) in
    let digest = Digestif.SHA256.(to_hex (digest_string encoded)) in
    let destinations = List.filter_map (fun (Encoded (_,job,_,queue)) ->
      Option.map (fun queue -> D.name job,D.version job,queue) queue) steps in
    let identity = Store.routed_identity ~digest destinations in
    Ok {members=List.length members;identity;steps;digest=Some digest}

  let progress (row : Store.header) =
    let counts = row.progress in
    let callback = Option.map (fun slot -> if slot = Key.success then Success else Failure) (Store.callback row) in
    {pending=Store.pending row;succeeded=counts.succeeded;failed=counts.failed;cancelled=counts.cancelled;callback}

  let operation_id id position = Option.to_result ~none:Error.Invalid_data (Key.step id position)
  let matches (header : Store.header) plan =
    header.identity = plan.identity && header.members = plan.members &&
    List.map fst header.jobs = List.map (fun (Encoded (position,_,_,_)) -> position) plan.steps
  let retained item id =
    item.job_id = id && id > 0L && item.pruned_job_id = Some id && item.requested_delay_ms = 0L

  let legacy_lookup lookup access ~operation_id =
    Result.map (Option.map (fun item -> item,None)) (lookup access ~operation_id)

  let routed_lookup (lookup : W.access -> operation_id:string -> (proof option,Error.t) result)
      access ~operation_id =
    Result.map (Option.map (fun proof -> proof.intent.evidence,Some proof))
      (lookup access ~operation_id)

  let agrees plan entry proof =
    match plan.digest,entry,proof with
    | None,_,_ -> true
    | Some expected,Some (Encoded (_,job,payload,Some queue)),Some (proof : proof) ->
        proof.plan_digest = expected && proof.intent.job_name = D.name job &&
        proof.intent.job_version = D.version job && proof.intent.destination = queue &&
        proof.intent.evidence.encoded_mode = payload &&
        proof.intent.evidence.requested_delay_ms = 0L
    | _ -> false

  let archived_phase proof receipt =
    match proof with
    | Some {archived=Some L.Archived_success;_} when receipt -> Ok L.Archived_success
    | Some {archived=Some L.Archived_failure;_} -> Ok L.Archived_failure
    | Some {archived=Some L.Archived_stop;_} when not receipt -> Ok L.Archived_stop
    | _ -> Error Error.Invalid_data

  let selected_callback counts =
    if counts.Store.cancelled > 0 then None
    else if counts.failed > 0 then Some Key.failure
    else Some Key.success

  let counts_and_callbacks rows =
    let zero : Store.progress = {succeeded=0;failed=0;cancelled=0} in
    List.fold_left (fun ((counts : Store.progress),callbacks) (position,phase) ->
      if position >= Key.max_members then counts,(position,phase)::callbacks
      else
        let counts = match phase with
          | Some L.Archived_success -> {counts with Store.succeeded=counts.succeeded+1}
          | Some L.Archived_failure -> {counts with Store.failed=counts.failed+1}
          | Some L.Archived_stop -> {counts with Store.cancelled=counts.cancelled+1}
          | None -> counts in
        counts,callbacks) (zero,[]) rows

  let terminal_callbacks selected callbacks =
    List.for_all (fun (position,phase) ->
      if Some position = selected then
        phase = Some L.Archived_success || phase = Some L.Archived_failure
      else phase = Some L.Archived_stop) callbacks

  let absent access ~lookup id plan =
    let entry slot = List.find_opt (fun (Encoded (position,_,_,_)) -> position = slot) plan.steps in
    let rec scan index rows seen =
      if index > Key.failure then
        if rows = [] then Ok Not_observed
        else if plan.digest = None then Ok Retired
        else if List.length rows <> List.length plan.steps then Ok Conflict
        else
          let counts,callbacks = counts_and_callbacks rows in
          if terminal_callbacks (selected_callback counts) callbacks then Ok Retired
          else Error Error.Invalid_data
      else
      let* operation_id = operation_id id index in
      let* observed = lookup access ~operation_id in
      match observed with
      | None -> scan (index+1) rows seen
      | Some (item,proof) when retained item item.job_id ->
          if not (agrees plan (entry index) proof) then Ok Conflict else
          let* present = W.find_opt access Storage.by_id item.job_id in
          if Option.is_some present || (Option.is_some plan.digest && List.mem item.job_id seen)
          then Error Error.Invalid_data else
          let* phase =
            if plan.digest = None then Ok None
            else Result.map Option.some (archived_phase proof item.receipt_present) in
          scan (index+1) ((index,phase)::rows) (item.job_id::seen)
      | Some _ -> Error Error.Invalid_data in
    scan 0 [] []

  let legacy_inspect access ~lookup id plan =
    let* stored = Store.get access id in
    match stored with
    | Some header when matches header plan -> Ok (Observed (progress header))
    | Some _ -> Ok Conflict
    | None -> absent access ~lookup id plan

  let append ~trace access record id plan ~physical ~floor ~full =
    let added = Int64.of_int (List.length plan.steps) in
    let refuse () = full := true; Error Error.Busy in
    if Int64.add physical added > Storage.capacity then refuse () else
    let* now = W.wall_now access in
    if Db_time.compare now floor < 0 then Error Error.Invalid_data else
    let rec insert placed = function
      | [] ->
          let* reserved = Store.reserve access in
          if not reserved then refuse () else
          let jobs = List.rev placed in
          let* header = Store.create access ~key:id ~identity:plan.identity ~members:plan.members ~jobs in
          let* () = Storage.Gate.charge access ~physical ~added now in
          Ok header
      | (Encoded (slot,job,payload,destination) as entry) :: tail ->
          let* operation_id = operation_id id slot in
          let* job_id =
            if slot < plan.members then Storage.create ?destination access ~operation_id ~job ~payload ~floor:now ~next:now
            else Storage.create_stage ?destination access ~operation_id ~job ~payload ~floor:now in
          let* () = attach_trace access ~job:job_id trace in
          let* () = record access ~operation_id ~job_id ~digest:plan.digest entry in
          insert ((slot,job_id)::placed) tail in
    insert [] plan.steps

  type member = Live of int * Storage.row * bool | Archived of int * L.archived_phase option

  let members access ~lookup (header : Store.header) plan =
    let rec scan rows = function
      | [] -> Ok (List.rev rows)
      | (Encoded (position,job,payload,destination) as entry) :: rest ->
          let* id = Option.to_result ~none:Error.Invalid_data (Store.job header position) in
          let* operation_id = operation_id header.key position in
          let* row = Storage.lookup access operation_id in
          let* evidence = lookup access ~operation_id in
          let* evidence,proof = Option.to_result ~none:Error.Invalid_data evidence in
          if not (agrees plan (Some entry) proof && evidence.job_id = id && evidence.encoded_mode = payload && evidence.requested_delay_ms = 0L)
          then Error Error.Invalid_data else
          match row with
          | None when retained evidence id ->
              let* still_exists = W.find_opt access Storage.by_id id in
              if Option.is_some still_exists then Error Error.Invalid_data else
              let* phase =
                if plan.digest = None then Ok None
                else Result.map Option.some (archived_phase proof evidence.receipt_present) in
              scan (Archived (position,phase)::rows) rest
          | Some row when row.id = id && row.name = D.name job &&
                          row.version = D.Storage.version job && evidence.pruned_job_id = None ->
              let* () = match destination with
                | None -> Ok ()
                | Some queue ->
                    let* stored = Queue_storage.Routing.for_job access row.id in
                    if stored = queue then Ok () else Error Error.Invalid_data in
              let shape = match L.phase row.lifecycle with
                | _ when Option.fold ~none:false ~some:(fun proof -> Option.is_some proof.archived) proof -> false
                | _ when Option.is_some plan.digest && L.is_stopped row.lifecycle ->
                    row.payload = "" && not evidence.receipt_present
                | L.Terminal L.Succeeded -> row.payload = "" && evidence.receipt_present
                | L.Terminal _ -> row.payload = ""
                | L.Waiting | L.Leased _ -> row.payload = payload &&
                    (not (L.is_staged row.lifecycle) || not evidence.receipt_present) in
              if shape then scan (Live (position,row,evidence.receipt_present)::rows) rest
              else Error Error.Invalid_data
          | _ -> Error Error.Invalid_data in
    scan [] plan.steps

  let consistent_routed header rows =
    let phase = function
      | Live (position,row,_) -> position,L.archived_phase row.Storage.lifecycle
      | Archived (position,phase) -> position,phase in
    let counts,_ = counts_and_callbacks (List.map phase rows) in
    counts = header.Store.progress &&
    List.for_all (function
      | Live (position,row,_) when position >= Key.max_members ->
          if Store.pending header > 0 then L.is_staged row.Storage.lifecycle
          else if Some position = Store.callback header then
            not (L.is_staged row.lifecycle || L.is_stopped row.lifecycle)
          else L.is_stopped row.lifecycle
      | Archived (position,phase) when position >= Key.max_members ->
          Store.pending header = 0 && terminal_callbacks (Store.callback header) [position,phase]
      | Live (_,row,_) -> not (L.is_staged row.Storage.lifecycle)
      | Archived _ -> true) rows

  let routed_inspect access ~lookup id plan =
    let* observed = Store.get access id in
    match observed with
    | None -> absent access ~lookup id plan
    | Some header when matches header plan ->
        let* rows = members access ~lookup header plan in
        let* current = Store.get access id in
        (match current with
         | None -> absent access ~lookup id plan
         | Some current when Store.same_plan header current && consistent_routed current rows ->
             Ok (Observed (progress current))
         | _ -> Error Error.Invalid_data)
    | Some _ -> Ok Conflict

  let legacy_record (adapter:adapter) access ~operation_id ~job_id ~digest:_ (Encoded (_,_,payload,_)) =
    adapter.record access ~operation_id ~job_id ~encoded_mode:payload ~delay_ms:0L

  let routed_record (adapter:routed_adapter) access ~operation_id ~job_id ~digest
      (Encoded (_,job,payload,destination)) =
    match digest,destination with
    | Some plan_digest,Some destination ->
        adapter.record access ~operation_id ~job_id ~encoded_mode:payload
          ~job_name:(D.name job) ~job_version:(D.version job) ~destination ~plan_digest
    | _ -> Error Error.Invalid_data

  let enqueue_with ~trace ~inspect ~lookup ~record ~pool ~work id plan =
    W.guard ~pool work (fun () -> within_scope Batch_scope work (fun () ->
      W.with_access ~pool work (fun access ->
        let* physical,floor = Storage.Gate.acquire access in
        let* known = inspect access ~lookup id plan in
        match known with
        | Not_observed ->
            let* header = append ~trace access record id plan ~physical ~floor ~full:(ref false) in
            Ok (progress header)
        | _ -> Error Error.Conflict)))

  let observe_error = function
    | Error.Commit_unknown -> Commit_unknown
    | Error.Invalid_data -> Indeterminate
    | _ -> Unavailable

  let submit_with ~trace ~inspect ~lookup ~record ~pool id plan =
    if nested_in_batch () then Unavailable else
    let full = ref false in
    let result = Postgres.Unit_of_work.run (Postgres.unit_of_work pool) (fun work ->
      within_scope Batch_scope work (fun () -> W.with_access ~pool work (fun access ->
        let* physical,floor = Storage.Gate.acquire access in
        let* known = inspect access ~lookup id plan in
        match known with
        | Not_observed ->
            let* header = append ~trace access record id plan ~physical ~floor ~full in
            Ok (Observed (progress header))
        | _ -> Ok known))) in
    match result with
    | Ok observed -> observed
    | Error Error.Busy when !full -> Full
    | Error error -> observe_error error

  let status_with ~inspect ~pool ~lookup id plan =
    if nested_in_batch () then Unavailable else
    let result = Postgres.Unit_of_work.run (Postgres.unit_of_work pool) (fun work ->
      within_scope Batch_scope work (fun () ->
        W.with_access ~pool work (fun access -> inspect access ~lookup id plan))) in
    match result with
    | Ok observed -> observed
    | Error Error.Commit_unknown -> Indeterminate
    | Error error -> observe_error error


  let enqueue_origin trace ~pool ~work ~(adapter:adapter) =
    enqueue_with ~trace ~inspect:legacy_inspect ~lookup:(legacy_lookup adapter.lookup)
      ~record:(legacy_record adapter) ~pool ~work
  let enqueue ~pool = enqueue_origin None ~pool
  let enqueue_traced ~trace ~pool = enqueue_origin (Some trace) ~pool
  let submit_origin trace ~pool ~(adapter:adapter) =
    submit_with ~trace ~inspect:legacy_inspect ~lookup:(legacy_lookup adapter.lookup)
      ~record:(legacy_record adapter) ~pool
  let submit ~pool = submit_origin None ~pool
  let submit_traced ~trace ~pool = submit_origin (Some trace) ~pool
  let submission_outcome = function
    | Observed _ -> S.Observed | Not_observed -> S.Not_observed | Retired -> S.Retired
    | Conflict -> S.Conflict | Full -> S.Full | Commit_unknown -> S.Commit_unknown
    | Indeterminate -> S.Indeterminate | Unavailable -> S.Unavailable

  let submit_request plan submit (request : _ S.request) =
    match plan ~members:request.members ?on_success:request.on_success ?on_failure:request.on_failure () with
    | Error _ -> S.Invalid
    | Ok plan -> submission_outcome (submit request.trace request.id plan)

  let submitter ~pool ~adapter registry =
    Queue_submission_capability.bind_batch
      (submit_request (plan registry) (fun trace -> submit_origin trace ~pool ~adapter))
  let status ~pool ~lookup = status_with ~inspect:legacy_inspect ~pool ~lookup:(legacy_lookup lookup)

  let cancellation ~pool ~lookup = Cancellation {pool;lookup=legacy_lookup lookup}
  let retirement ~pool ~lookup = Retirement {pool;lookup=legacy_lookup lookup}

  let in_operator_work authority f =
    Postgres.Unit_of_work.run (Postgres.unit_of_work authority.pool) (fun work ->
      within_scope Batch_scope work (fun () -> W.with_access ~pool:authority.pool work f))

  let cancel (Cancellation authority) id plan =
    if nested_in_batch () then Unchanged Unavailable else
    let run access =
      let* header = Store.get access id in
      match header with
      | None -> Result.map (fun status -> Unchanged status) (absent access ~lookup:authority.lookup id plan)
      | Some header when not (matches header plan) -> Ok (Unchanged Conflict)
      | Some header when Store.pending header = 0 ->
          if plan.digest = None then Ok (Unchanged (Observed (progress header)))
          else Result.map (fun status -> Unchanged status) (routed_inspect access ~lookup:authority.lookup id plan)
      | Some header ->
          let* rows = members access ~lookup:authority.lookup header plan in
          let* locked = Store.hold access id in
          let* locked = Option.to_result ~none:Error.Invalid_data locked in
          if not (Store.same_plan header locked) ||
             (Option.is_some plan.digest && not (consistent_routed locked rows))
          then Error Error.Invalid_data else
          if Store.pending locked = 0 then Ok (Unchanged (Observed (progress locked))) else
          let rec partition active dormant = function
            | [] -> Ok (List.rev active,List.rev dormant)
            | Archived _ :: tail -> partition active dormant tail
            | Live (slot,row,false) :: tail when slot >= Key.max_members && L.is_staged row.lifecycle ->
                partition active (row::dormant) tail
            | Live (slot,row,receipt) :: tail when slot < Key.max_members && not (L.is_staged row.lifecycle) ->
                (match L.phase row.lifecycle with
                 | L.Terminal _ -> partition active dormant tail
                 | L.Waiting | L.Leased _ -> partition ((row,receipt)::active) dormant tail)
            | _ -> Error Error.Invalid_data in
          let* outstanding,callbacks = partition [] [] rows in
          if List.length outstanding <> Store.pending locked ||
             List.length callbacks <> List.length locked.jobs - locked.members then Error Error.Invalid_data
          else if List.exists (fun (row,_) -> match L.phase row.Storage.lifecycle with L.Leased _ -> true | _ -> false) outstanding then Ok In_flight
          else if List.exists snd outstanding then Ok Receipt_present
          else
            let* now = W.wall_now access in
            let rec stop update = function
              | [] -> Ok ()
              | (row : Storage.row) :: tail ->
                  let* next = Result.map_error (fun _ -> Error.Invalid_data) (update ~now row.lifecycle) in
                  let* () = Storage.stop_waiting access row next in
                  stop update tail in
            let* () = stop L.stop_waiting (List.map fst outstanding) in
            let* () = stop L.stop_staged callbacks in
            let* complete = Store.cancel_pending access locked in
            Ok (Cancelled (progress complete)) in
    match in_operator_work authority run with
    | Ok observed -> observed
    | Error error -> Unchanged (observe_error error)

  let retire (Retirement authority) id plan =
    if nested_in_batch () then Retire_unchanged Unavailable else
    let run access =
      let* header = Store.get access id in
      match header with
      | None -> Result.map (fun status -> Retire_unchanged status) (absent access ~lookup:authority.lookup id plan)
      | Some header when not (matches header plan) -> Ok (Retire_unchanged Conflict)
      | Some header when Store.pending header <> 0 -> Ok Retention_pending
      | Some header ->
          let rec archived rows = function
            | [] ->
                if plan.digest = None || consistent_routed header rows then Ok true
                else Error Error.Invalid_data
            | (Encoded (position,_,payload,_) as entry) :: tail ->
                let* job_id = Option.to_result ~none:Error.Invalid_data (Store.job header position) in
                let* row = W.find_opt access Storage.by_id job_id in
                if Option.is_some row then Ok false else
                let* operation_id = operation_id id position in
                let* evidence = authority.lookup access ~operation_id in
                match evidence with
                | Some (item,proof) when retained item job_id && item.encoded_mode = payload &&
                                         agrees plan (Some entry) proof ->
                    let* phase =
                      if plan.digest = None then Ok None
                      else Result.map Option.some (archived_phase proof item.receipt_present) in
                    archived (Archived (position,phase)::rows) tail
                | _ -> Error Error.Invalid_data in
          let* ready = archived [] plan.steps in
          if not ready then Ok Retention_pending else
            let* removed = Store.retire access header in
            if removed then Ok Deleted else
            Result.map (fun status -> Retire_unchanged status) (absent access ~lookup:authority.lookup id plan) in
    match in_operator_work authority run with
    | Ok observed -> observed
    | Error error -> Retire_unchanged (observe_error error)

  module Routed = struct
    type step = routed_step
    type evidence = proof = {intent:routed_intent;plan_digest:string;archived:L.archived_phase option}
    type adapter = routed_adapter = {
      lookup:W.access -> operation_id:string -> (evidence option,Error.t) result;
      record:W.access -> operation_id:string -> job_id:int64 -> encoded_mode:string ->
        job_name:string -> job_version:int -> destination:D.Queue.t -> plan_digest:string ->
        (unit, Error.t) result;
    }
    type nonrec canceller = canceller
    type nonrec retirer = retirer

    type member = {name:string; version:int; queue:D.Queue.t}
    type description = {members:member list; success:member option; failure:member option}

    let routing_schema = Queue_storage.Routing.batch_install
    let step = S.Routed.step
    let plan = routed_plan
    let describe plan =
      let positions = List.filter_map (fun (Encoded (position,job,_,queue)) ->
        Option.map (fun queue -> position,{name=D.name job;version=D.version job;queue}) queue) plan.steps in
      {members=List.filter_map (fun (slot,item) -> if slot < plan.members then Some item else None) positions;
       success=List.assoc_opt Key.success positions;
       failure=List.assoc_opt Key.failure positions}

    let submit_origin trace ~pool ~(adapter:adapter) =
      submit_with ~trace ~inspect:routed_inspect ~lookup:(routed_lookup adapter.lookup)
        ~record:(routed_record adapter) ~pool
    let submit ~pool = submit_origin None ~pool
    let submit_traced ~trace ~pool = submit_origin (Some trace) ~pool
    let submitter ~pool ~adapter registry =
      Queue_submission_capability.bind_batch (fun (default,request) ->
        submit_request (plan registry ?default) (fun trace -> submit_origin trace ~pool ~adapter) request)
    let enqueue_origin trace ~pool ~work ~(adapter:adapter) =
      enqueue_with ~trace ~inspect:routed_inspect ~lookup:(routed_lookup adapter.lookup)
        ~record:(routed_record adapter) ~pool ~work
    let enqueue ~pool = enqueue_origin None ~pool
    let enqueue_traced ~trace ~pool = enqueue_origin (Some trace) ~pool
    let status ~pool ~lookup = status_with ~inspect:routed_inspect ~pool ~lookup:(routed_lookup lookup)
    let cancellation ~pool ~lookup = Cancellation {pool;lookup=routed_lookup lookup}
    let retirement ~pool ~lookup = Retirement {pool;lookup=routed_lookup lookup}
    let cancel = cancel
    let retire = retire
  end
end
