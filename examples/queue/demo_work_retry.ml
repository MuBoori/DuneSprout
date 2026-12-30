open Framework_db
module P = Postgres
module W = P.Work
module Q = Query
module S = Sql_type
module L = Queue_lifecycle
module D = Queue_declaration
module Producer = Queue_producer
module Submission = Demo_work_submission
module J = Queue_storage.Columns.Job
module G = Queue_storage.Columns.Gate
module I = Demo_work_tables.Item
module R = Demo_work_tables.Receipt

type request = {source:int64; key:string; operation:Producer.operation_id}
type result_state =
  | Recorded of {source_job_id:int64; target_job_id:int64}
  | Forgotten of {source_job_id:int64; target_job_id:int64}
  | Not_observed | Not_eligible | Not_retired | Conflict | Full | Lineage_full
  | Indeterminate | Commit_unknown | Unavailable

let request ~source_job_id ~operation_id =
  if String.length source_job_id > 19 then None else
  match Int64.of_string_opt source_job_id,Producer.operation_id operation_id with
  | Some source,Ok operation when source > 0L && Int64.to_string source = source_job_id ->
      Some {source; key=operation_id; operation}
  | _ -> None

let ( let* ) = Result.bind
let n = S.int64
let time = Db_time.scalar
let key = Queue_storage.Columns.operation_key
let scalar = S.scalar
let pair = S.pair
let fields a b = Q.pair (Q.field a) (Q.field b)
let limit = 4096L
let lifetime = Result.get_ok (Db_time.span_ms 604800000L)
let immediate = Result.get_ok (Producer.delay 0L)
let gate = Q.lock_key (Q.Key.unique G.gate_key) (fields G.physical G.floor_ms)
let with_gate pool callback =
  P.Unit_of_work.run (P.unit_of_work pool) (fun work ->
    let* anchor = W.with_access ~pool work (fun access -> W.lock access gate 1L) in
    match anchor with
    | Some (physical,floor) when physical >= 0L && physical <= 4096L ->
        callback work ~physical ~floor
    | _ -> Error Error.Invalid_data)

let database_result = function
  | Ok result -> result
  | Error Error.Commit_unknown -> Commit_unknown
  | Error Error.Conflict -> Conflict
  | Error Error.Invalid_data -> Indeterminate
  | Error _ -> Unavailable

let lineage = Q.table "demo_work_retries"
let slot = Q.column lineage "slot" n
let source_job = Q.column lineage "source_job_id" n
let source_item = Q.column lineage "source_item_id" n
let operation_id = Q.column lineage "operation_id" key
let target_job = Q.column lineage "target_job_id" n
let target_item = Q.column lineage "target_item_id" n
let created = Q.column lineage "created_ms" time
let evidence = Q.pair (fields slot source_job) (Q.pair (fields source_item operation_id)
    (Q.pair (fields target_job target_item) (Q.field created)))
let identity = pair (scalar n) (scalar key)
let match_key = Q.or_ (Q.equal source_job (Q.left (Q.param n)))
    (Q.equal operation_id (Q.right (scalar n) (Q.param key)))
let read = Q.Read.select lineage ~params:identity evidence ~where:match_key ~order_by:[Q.asc slot] ~limit:2
let current = Q.select lineage ~params:identity evidence ~where:match_key ~order_by:[Q.asc slot] ~limit:2
let occupied = Q.select lineage ~params:(pair (scalar n) (scalar n)) (Q.field slot)
  ~where:(Q.between slot ~lower:(Q.left (Q.param n)) ~upper:(Q.right (scalar n) (Q.param n)))
  ~order_by:[Q.asc slot] ~limit:1000
let delete = Q.delete lineage ~params:(scalar n) ~where:(Q.equal slot (Q.param n))

let insert =
  let head = pair (scalar n) (scalar key) in
  let ids = pair (pair (scalar n) (scalar n)) (pair (scalar n) (scalar n)) in
  let tail = pair ids (scalar time) in
  let h parameter = Q.left parameter in
  let rest parameter = Q.right head parameter in
  let source parameter = rest (Q.left (Q.left parameter)) in
  let target parameter = rest (Q.left (Q.right (pair (scalar n) (scalar n)) parameter)) in
  Q.insert lineage ~params:(pair head tail) [
    Q.set slot (h (Q.left (Q.param n)));
    Q.set operation_id (h (Q.right (scalar n) (Q.param key)));
    Q.set source_job (source (Q.left (Q.param n)));
    Q.set source_item (source (Q.right (scalar n) (Q.param n)));
    Q.set target_job (target (Q.left (Q.param n)));
    Q.set target_item (target (Q.right (scalar n) (Q.param n)));
    Q.set created (rest (Q.right ids (Q.param time)));
  ] ~returning:(Q.field slot)

type observed = Fresh | Different | Found of {
  slot:int64; source_item:int64; target:int64; target_item:int64; created:Db_time.t
}
let classify request = function
  | [] -> Ok Fresh
  | [((slot,source),((source_item,key),((target,target_item),created)))]
    when slot > 0L && slot <= 4096L && source > 0L && target > source &&
         source_item > 0L && target_item > source_item ->
      if source = request.source && key = request.key
      then Ok (Found {slot;source_item;target;target_item;created}) else Ok Different
  | [_] -> Error Error.Invalid_data
  | _ -> Ok Different

let status ~pool request =
  let route = P.Read_router.create ~primary:pool ~standby:pool in
  let result =
    let* rows = P.Read_router.collect route read (request.source,request.key) in
    let* present = classify request rows in
    Ok (match present with
      | Fresh -> Not_observed | Different -> Conflict
      | Found link -> Recorded {source_job_id=request.source;target_job_id=link.target}) in
  database_result result

let source_row = Q.find J.table ~params:(scalar n)
  (Q.pair (fields J.op_key J.job_name) (Q.pair (fields J.version J.payload)
    (Q.pair (fields J.active J.state) (Q.pair (fields J.attempt J.reason) (fields J.floor_ms J.next_ms)))))
  ~where:(Q.equal J.id (Q.param n))

let work_item = Q.find I.table ~params:(scalar key)
  (Q.pair (fields I.id I.original_job_id)
    (Q.pair (fields I.mode I.requested_delay_ms) (Q.field I.pruned_job_id)))
  ~where:(Q.equal I.op_key (Q.param key))

let receipt = Q.find R.table ~params:(scalar n) (Q.field R.work_item_id)
  ~where:(Q.equal R.work_item_id (Q.param n))

let eligible access ~physical request =
  let* source = W.find_opt access source_row request.source in
  match source with
  | None -> Ok None
  | Some ((old_key,name),((version,payload),((active,state_code),((attempts,reason),(floor_ms,next_ms))))) ->
      if name <> D.name Submission.job || version <> Int64.of_int (D.version Submission.job) ||
         not (D.is_submission_key old_key) || old_key = request.key then Ok None else
      let* lifecycle = L.restore {active;state_code;attempts;reason;floor_ms;next_ms}
        |> Result.map_error (fun _ -> Error.Invalid_data) in
      match L.phase lifecycle with
      | L.Terminal L.Exhausted when physical > 0L && payload = "" ->
          (* Terminal rows are immutable to workers. Retention and submission
             are serialized by the already held queue gate. *)
          let* item = W.find_opt access work_item old_key in
          (match item with
           | Some ((id,job_id),((mode,delay),None)) when id > 0L && job_id = request.source &&
               Submission.valid_request ~operation_id:old_key ~delay_ms:delay ->
               let* seen = W.find_opt access receipt id in
               (match seen,D.Codec.decode (D.codec Submission.job) mode with
                | Some _,_ -> Ok None
                | None,Some intent -> Ok (Some (id,intent))
                | None,None -> Error Error.Invalid_data)
           | _ -> Error Error.Invalid_data)
      | L.Terminal L.Exhausted -> Error Error.Invalid_data
      | _ -> Ok None

let free_slot access =
  let rec window start =
    if start > limit then Ok None else
    let upper = Int64.min limit (Int64.add start 999L) in
    let* slots = W.collect access occupied (start,upper) in
    let rec first candidate = function
      | [] when candidate > upper -> window candidate
      | [] -> Ok (Some candidate)
      | slot :: rest when slot = candidate -> first (Int64.succ candidate) rest
      | slot :: _ when slot > candidate && slot <= upper -> Ok (Some candidate)
      | _ -> Error Error.Invalid_data in
    first start slots in
  window 1L

let monotone access floor =
  let* now = W.wall_now access in
  if Db_time.compare now floor >= 0 then Ok now else Error Error.Invalid_data

let retry ~pool registry request =
  let result =
    let* producer = Submission.bind ~pool registry |> Result.map_error (fun _ -> Error.Invalid_config) in
    with_gate pool (fun work ~physical ~floor:_ ->
      let join operation = W.with_access ~pool work operation in
      let* rows = join (fun access -> W.collect access current (request.source,request.key)) in
      let* present = classify request rows in
      match present with
      | Found link -> Ok (Recorded {source_job_id=request.source; target_job_id=link.target})
      | Different -> Ok Conflict
      | Fresh ->
          let* source = join (fun access -> eligible access ~physical request) in
          match source with
          | None -> Ok Not_eligible
          | Some _ when physical = 4096L -> Ok Full
          | Some (source_item,intent) ->
              let* position = join free_slot in
              match position with
              | None -> Ok Lineage_full
              | Some slot ->
                  Submission.with_admission producer ~work (fun admission ->
                    let* job_id = Submission.enqueue producer admission ~work request.operation ~delay:immediate intent in
                    let target_job_id = Producer.job_id_to_int64 job_id in
                    join (fun access ->
                      let* target = W.find_opt access work_item request.key in
                      match target with
                      | Some ((target_item,stored_job),((_,0L),None)) when stored_job = target_job_id ->
                          let* charged = W.lock access gate 1L in
                          let* now = match charged with
                            | Some (_,floor) -> monotone access floor
                            | None -> Error Error.Invalid_data in
                          let* installed = W.find access insert
                            ((slot,request.key),(((request.source,source_item),(target_job_id,target_item)),now)) in
                          if installed = slot then Ok (Recorded {source_job_id=request.source;target_job_id})
                          else Error Error.Invalid_data
                      | _ -> Error Error.Invalid_data))) in
  database_result result

let work_marker = Q.find I.table ~params:(scalar n) (fields I.original_job_id I.pruned_job_id)
  ~where:(Q.equal I.id (Q.param n))
let queue_present = Q.find J.table ~params:(scalar n) (Q.field J.id)
  ~where:(Q.equal J.id (Q.param n))

let verified_pruned access item job =
  let* marker = W.find_opt access work_marker item in
  match marker with
  | Some (original,None) when original = job -> Ok false
  | Some (original,Some pruned) when original = job && pruned = job ->
      let* found = W.find_opt access queue_present job in
      if found = None then Ok true else Error Error.Invalid_data
  | _ -> Error Error.Invalid_data

let forget ~pool request =
  let result = with_gate pool (fun work ~physical:_ ~floor ->
    W.with_access ~pool work (fun access ->
      let* rows = W.collect access current (request.source,request.key) in
      let* present = classify request rows in
      match present with
      | Fresh -> Ok Not_observed
      | Different -> Ok Conflict
      | Found link ->
          let* now = monotone access floor in
          let* after = Db_time.add link.created lifetime in
          if Db_time.compare now after < 0 then Ok Not_retired else
          let* source_pruned = verified_pruned access link.source_item request.source in
          let* target_pruned = verified_pruned access link.target_item link.target in
          if not (source_pruned && target_pruned) then Ok Not_retired else
          let* affected = W.exec access delete link.slot in
          if affected = 1 then Ok (Forgotten {source_job_id=request.source;target_job_id=link.target})
          else Error Error.Invalid_data)) in
  database_result result
