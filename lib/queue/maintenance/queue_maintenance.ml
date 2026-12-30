open Framework_db
module Q = Query
module W = Postgres.Work
module C = Queue_storage.Columns
module G = C.Gate
module J = C.Job
module D = Queue_declaration
module L = Queue_lifecycle

type adapter = W.access -> operation_id:string -> job_id:int64 -> phase:L.terminal ->
  (unit, Error.t) result
type registration = Register : 'a D.job * adapter -> registration
type stop = Empty | Limit | Retention_blocked | Repair_required | Indeterminate | Unavailable | Invalid_limit
type report = {pruned : int; stop : stop}
type step = Deleted | Stop of stop

let ( let* ) = Result.bind
let scalar = Sql_type.scalar
let number = Sql_type.int64
let instant = Db_time.scalar
let fields a b = Q.pair (Q.field a) (Q.field b)
let key column = Q.Key.identity column
let gate = Q.lock_key (Q.Key.unique G.gate_key) (fields G.physical G.floor_ms)
let due =
  let flag = scalar Sql_type.bool in
  Q.select J.table ~params:(Sql_type.pair flag (scalar instant)) (Q.field J.id)
    ~where:(Q.and_ (Q.equal J.active (Q.left (Q.param Sql_type.bool)))
              (Q.at_or_before J.next_ms (Q.right flag (Q.param instant))))
    ~order_by:[Q.asc J.next_ms; Q.asc J.id] ~limit:1
let job = Q.lock_key (key J.id)
    (Q.pair (fields J.op_key J.job_name)
       (Q.pair (fields J.version J.payload)
          (Q.pair (fields J.active J.state)
             (Q.pair (fields J.attempt J.reason) (fields J.floor_ms J.next_ms)))))
let delete = Q.delete J.table ~params:(scalar number) ~where:(Q.equal J.id (Q.param number))
let update_gate =
  let values = Sql_type.pair (scalar number) (scalar instant) in
  Q.update G.table ~params:(Sql_type.pair values (scalar number))
    [Q.set G.physical (Q.left (Q.left (Q.param number)));
     Q.set G.floor_ms (Q.left (Q.right (scalar number) (Q.param instant)))]
    ~where:(Q.equal G.gate_key (Q.right values (Q.param number)))
let exactly_one = function 1 -> Ok () | _ -> Error Error.Invalid_data
let later_now a floor =
  let* now = W.wall_now a in
  if Db_time.compare now floor < 0 then Error Error.Invalid_data else Ok now

let remove a resolve ~id ~physical ~cutoff =
  let* locked = W.lock a job id in
  match locked with
  | Some ((operation_id,name), ((version,payload), ((active,state_code), ((attempts,reason),(floor_ms,next_ms))))) ->
      if not (D.is_submission_key operation_id || Option.is_some (D.delivery_key_of_string operation_id) ||
              Option.is_some (D.Chain_key.read operation_id) ||
              Option.is_some (D.Batch_key.read operation_id))
      then Error Error.Invalid_data else
      let* state = L.restore {active; state_code; attempts; reason; floor_ms; next_ms}
        |> Result.map_error (fun _ -> Error.Invalid_data) in
      let* now = later_now a cutoff in
      (match L.phase state with
       | L.Terminal _ when payload = "" && Db_time.compare now next_ms >= 0 && physical > 0L ->
           (let* adapter = resolve ~name ~version ~operation_id in
            match adapter with
            | None -> Ok (Stop Retention_blocked)
            | Some mark ->
                let* () = mark a ~operation_id ~job_id:id ~state in
                let* final = later_now a now in
                let* n = W.exec a delete id in
                let* () = exactly_one n in
                let* n = W.exec a update_gate ((Int64.pred physical,final),1L) in
                let* () = exactly_one n in Ok Deleted)
       | _ -> Error Error.Invalid_data)
  | None -> Error Error.Invalid_data

let one pool resolve =
  Postgres.Unit_of_work.run (Postgres.unit_of_work pool) (fun work ->
    W.with_access ~pool work (fun a ->
      let* g = W.lock a gate 1L in
      match g with
      | Some (physical,floor) when physical >= 0L && physical <= 4096L ->
          let* cutoff = later_now a floor in
          let* rows = W.collect a due (false,cutoff) in
          (match rows with
           | [] -> Ok (Stop Empty)
           | [id] when id > 0L -> remove a resolve ~id ~physical ~cutoff
           | _ -> Error Error.Invalid_data)
      | _ -> Error Error.Invalid_data))

let valid_limit limit = limit >= 1 && limit <= 32

let run ~pool ~resolve ~limit =
  let rec loop pruned =
    if pruned = limit then {pruned; stop=Limit} else match one pool resolve with
      | Ok Deleted -> loop (pruned + 1)
      | Ok (Stop stop) -> {pruned; stop}
      | Error Error.Commit_unknown -> {pruned; stop=Indeterminate}
      | Error Error.Invalid_data -> {pruned; stop=Repair_required}
      | Error _ -> {pruned; stop=Unavailable} in
  if not (valid_limit limit) then {pruned=0; stop=Invalid_limit} else loop 0

let ordinary_resolver resolve ~name ~version ~operation_id =
  match D.Storage.decode_version version with
  | Some (D.Storage.Ordinary,_) -> resolve ~name ~version ~operation_id
  | Some (D.Storage.Routed,_) -> Ok None
  | None when Option.is_some (D.Storage.decode_routed_chain_version version) &&
              Option.is_some (D.Chain_key.read operation_id) -> Ok None
  | None when Option.is_some (D.Storage.decode_routed_batch_version version) &&
              Option.is_some (D.Batch_key.read operation_id) -> Ok None
  | None -> Error Error.Invalid_data

let legacy_marker mark access ~operation_id ~job_id ~state =
  match L.phase state with
  | L.Terminal phase -> mark access ~operation_id ~job_id ~phase
  | _ -> Error Error.Invalid_data

let prune ~pool ~resolve ~limit =
  run ~pool ~limit ~resolve:(ordinary_resolver (fun ~name ~version ~operation_id ->
    match resolve ~name ~version with
    | None -> Ok None
    | Some mark when D.is_submission_key operation_id -> Ok (Some (legacy_marker mark))
    | Some _ -> Error Error.Invalid_data))

let prune_registered ~pool ~resolve ~limit =
  run ~pool ~limit ~resolve:(ordinary_resolver (fun ~name ~version ~operation_id ->
    match resolve ~name ~version with
    | None -> Ok None
    | Some (Register (job, mark)) when D.name job = name && D.Storage.version job = version &&
                                      D.accepts_key job operation_id -> Ok (Some (legacy_marker mark))
    | Some _ -> Error Error.Invalid_data))

type routed_adapter = W.access -> operation_id:string -> job_id:int64 ->
  phase:L.terminal -> destination:D.Queue.t -> (unit, Error.t) result

type routed_registration = Routed : 'a D.job * routed_adapter -> routed_registration

type routed_batch_adapter = W.access -> operation_id:string -> job_id:int64 ->
  phase:L.archived_phase -> destination:D.Queue.t -> (unit, Error.t) result

type routed_batch_registration = Routed_batch : 'a D.job * routed_batch_adapter -> routed_batch_registration

let prune_with_routed_jobs ~pool ~resolve ~resolve_routed ~resolve_routed_chain ~resolve_routed_batch ~limit =
  let routed resolve ~name ~version ~logical ~operation_id =
    match resolve ~name ~version:(Int64.of_int logical) with
    | None -> Ok None
    | Some (Routed (job,mark)) when D.name job = name && D.Storage.version job = version &&
                                   D.accepts_key job operation_id ->
        (match D.routing job with
         | None -> Error Error.Invalid_data
         | Some routing ->
             let mark access ~operation_id ~job_id ~state =
               let* destination = Queue_storage.Routing.for_job access job_id in
               let* () =
                 if not (D.chain_job job) then Ok () else
                   let* _, pinned = Queue_storage.Chain.find_routed_layout access ~job:job_id in
                   if pinned = destination then Ok () else Error Error.Invalid_data in
               if List.mem destination routing.allowed then
                 legacy_marker (mark ~destination) access ~operation_id ~job_id ~state
               else Error Error.Invalid_data in
             Ok (Some mark))
    | Some _ -> Error Error.Invalid_data in
  let routed_batch ~name ~version ~logical ~operation_id key position =
    match resolve_routed_batch ~name ~version:(Int64.of_int logical) with
    | None -> Ok None
    | Some (Routed_batch (job,mark))
      when D.name job = name && D.Storage.version job = version && D.accepts_key job operation_id ->
        let mark access ~operation_id ~job_id ~state =
          let* phase = Option.to_result ~none:Error.Invalid_data (L.archived_phase state) in
          let* destination = Queue_storage.Routing.for_job access job_id in
          let* header = Queue_storage.Job_batch.get access key in
          let* header = Option.to_result ~none:Error.Invalid_data header in
          let* _, (pinned_name,pinned_version,pinned) =
            Queue_storage.Job_batch.routed_member header position in
          if Queue_storage.Job_batch.job header position = Some job_id && pinned = destination &&
             pinned_name = name && pinned_version = logical &&
             Option.fold ~none:false ~some:(fun routing -> List.mem destination routing.D.allowed) (D.routing job)
          then mark access ~operation_id ~job_id ~phase ~destination
          else Error Error.Invalid_data in
        Ok (Some mark)
    | Some _ -> Error Error.Invalid_data in
  run ~pool ~limit ~resolve:(fun ~name ~version ~operation_id ->
    match D.Storage.decode_version version with
    | Some (D.Storage.Ordinary,_) ->
        (match resolve ~name ~version with
         | None -> Ok None
         | Some (Register (job,mark)) when D.name job = name && D.Storage.version job = version &&
                                           D.accepts_key job operation_id -> Ok (Some (legacy_marker mark))
         | Some _ -> Error Error.Invalid_data)
    | Some (D.Storage.Routed,logical) ->
        routed resolve_routed ~name ~version ~logical ~operation_id
    | None ->
        match D.Storage.decode_routed_chain_version version with
        | Some logical when Option.is_some (D.Chain_key.read operation_id) ->
            routed resolve_routed_chain ~name ~version ~logical ~operation_id
        | _ ->
            match D.Storage.decode_routed_batch_version version, D.Batch_key.read operation_id with
            | Some logical,Some (key,position) -> routed_batch ~name ~version ~logical ~operation_id key position
            | _ -> Error Error.Invalid_data)

let prune_with_routed_chains ~pool ~resolve ~resolve_routed ~resolve_routed_chain ~limit =
  prune_with_routed_jobs ~pool ~resolve ~resolve_routed ~resolve_routed_chain
    ~resolve_routed_batch:(fun ~name:_ ~version:_ -> None) ~limit

let prune_with_routes ~pool ~resolve ~resolve_routed ~limit =
  prune_with_routed_chains ~pool ~resolve ~resolve_routed
    ~resolve_routed_chain:(fun ~name:_ ~version:_ -> None) ~limit

type failure = Rejected | Exhausted | Quarantined of L.quarantine_reason
type failed_job = {
  id : int64;
  job : (string * int) option;
  failure : failure;
  attempts : int;
  failed_at : Db_time.t;
  prune_after : Db_time.t;
}
type failed_request = {limit : int; upper : int64}
type failed_page = {jobs : failed_job list; next_before : int64 option}

let failed_request ?before ~limit () =
  if not (valid_limit limit) then Error `Invalid_limit
  else match before with
    | Some id when id <= 0L -> Error `Invalid_before
    | Some id -> Ok {limit;upper=Int64.pred id}
    | None -> Ok {limit;upper=Int64.max_int}

let failed_rows =
  let pair = Sql_type.pair (scalar number) (scalar number) in
  let left = Q.left (Q.param number) and right = Q.right (scalar number) (Q.param number) in
  Q.Read.select J.table ~params:(Sql_type.pair pair pair)
    (Q.pair (fields J.id J.job_name)
       (Q.pair (fields J.version J.active)
          (Q.pair (fields J.state J.attempt) (Q.pair (Q.field J.reason) (fields J.floor_ms J.next_ms)))))
    ~where:(Q.and_
      (* These are the persisted failure and quarantine state codes. The
         lifecycle decoder also checks the active flag, reason and generation. *)
      (Q.one_of J.state [Q.left left; Q.left right])
      (Q.between J.id ~lower:(Q.right pair left) ~upper:(Q.right pair right)))
    ~order_by:[Q.desc J.id] ~limit:33

let failed ~pool ~registry request =
  (* Use only the primary read route and its database-enforced read-only
     transaction. This maintenance credential also supports separate pruning. *)
  let primary = Postgres.Read_router.create ~primary:pool ~standby:pool in
  let* rows = Postgres.Read_router.collect ~consistency:Fresh primary failed_rows
    ((3L,4L),(Int64.min_int,request.upper)) in
  let declared = Queue_bootstrap.declarations registry in
  let decode ((id,name),((version,active),((state_code,attempts),(reason,(floor_ms,next_ms))))) =
    if id <= 0L then Error Error.Invalid_data else
    let* state = L.restore {active;state_code;attempts;reason;floor_ms;next_ms}
      |> Result.map_error (fun _ -> Error.Invalid_data) in
    let* failure = match L.phase state with
      | Terminal Rejected -> Ok Rejected
      | Terminal Exhausted -> Ok Exhausted
      | Terminal (Quarantined reason) -> Ok (Quarantined reason)
      | Terminal Succeeded | Waiting | Leased _ -> Error Error.Invalid_data in
    let job = List.find_map (fun (Queue_bootstrap.Declare job) ->
      if name = D.name job && version = D.Storage.version job
      then Some (D.name job,D.version job) else None) declared in
    Ok {id;job;failure;attempts=Int64.to_int attempts;failed_at=L.floor state;prune_after=L.next state} in
  let rec page remaining previous acc = function
    | [] -> Ok {jobs=List.rev acc;next_before=None}
    | _ :: _ when remaining = 0 -> Ok {jobs=List.rev acc;next_before=previous}
    | row :: tail ->
        let* job = decode row in
        page (remaining-1) (Some job.id) (job::acc) tail in
  page request.limit None [] rows
