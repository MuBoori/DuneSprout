open Framework_db
module T = Demo_event_tables
module O = T.Occurrence
module D = T.Delivery
module G = T.Gate
module Q = Query
module S = Sql_type
module W = Postgres.Work
type header = (int64 * string) * ((string * int64) * (int64 * int64))
type delivery = ((int64 * string) * (int64 * int64 option)) *
                ((int64 * int64) * ((string * int64) * (string * int64)))
let ( let* ) = Result.bind
let n = S.int64
let typ = S.scalar
let pair a b = S.pair (typ a) (typ b)
let first a = Q.left (Q.param a)
let second a b = Q.right (typ a) (Q.param b)
let fields a b = Q.pair (Q.field a) (Q.field b)
let lookup column scalar = Q.equal column (Q.param scalar)
let positive id = if id > 0L then Ok id else Error Error.Invalid_data

let gate = Q.lock_key (Q.Key.unique G.gate_key) (Q.field G.retained)
let capacity = 4096L
let acquire access =
  let* row = W.lock access gate 1L in
  match row with Some retained when retained >= 0L && retained <= capacity -> Ok retained
  | _ -> Error Error.Invalid_data

let occurrence = Q.find O.table ~params:(typ T.event_key)
  (Q.pair (fields O.id O.payload)
     (Q.pair (fields O.event_name O.event_version) (fields O.plan_version O.plan_count)))
  ~where:(lookup O.event_key T.event_key)
let deliveries = Q.select D.table ~params:(typ n)
  (Q.pair (Q.pair (fields D.id D.op_key) (fields D.original_job_id D.pruned_job_id))
     (Q.pair (fields D.slot D.ordinal)
        (Q.pair (fields D.listener_name D.listener_version) (fields D.job_name D.job_version))))
  ~where:(lookup D.occurrence_id n) ~order_by:[Q.asc D.ordinal] ~limit:9
let delivery_owners =
  let key = T.short_text in
  let two = pair key key in
  let four = S.pair two two in
  let duplicate params refs = List.map Q.left refs @ List.map (Q.right params) refs in
  let refs = duplicate four (duplicate two [first key; second key key]) in
  Q.select D.table ~params:(S.pair four four) (fields D.op_key D.occurrence_id)
    ~where:(Q.one_of D.op_key refs) ~order_by:[Q.asc D.op_key] ~limit:9
let job_id = Queue_storage.Columns.Job.id
let live_id = Q.find Queue_storage.Columns.Job.table ~params:(typ n) (Q.field job_id) ~where:(lookup job_id n)

let add_occurrence =
  let identity = pair T.event_key T.name and intent = pair n T.short_text and plan = pair n n in
  let body p = Q.right identity (Q.left p) and policy p = Q.right identity (Q.right intent p) in
  Q.insert O.table ~params:(S.pair identity (S.pair intent plan))
    [Q.set O.event_key (Q.left (first T.event_key)); Q.set O.event_name (Q.left (second T.event_key T.name));
     Q.set O.event_version (body (first n)); Q.set O.payload (body (second n T.short_text));
     Q.set O.plan_version (policy (first n)); Q.set O.plan_count (policy (second n n))]
    ~returning:(Q.field O.id)
let charge = Q.update G.table ~params:(pair n n) [Q.set G.retained (first n)]
  ~where:(Q.equal G.gate_key (second n n))

let create_occurrence access ~key ~event_name ~event_version ~payload ~count ~retained =
  let* id = W.find access add_occurrence ((key,event_name),((event_version,payload),(1L,count))) in
  let* id = positive id in
  let* changed = W.exec access charge (Int64.succ retained,1L) in
  if changed = 1 then Ok id else Error Error.Invalid_data

let add_delivery =
  let numbers = pair n n and definition = pair T.name n and link = pair T.short_text n in
  let position = S.pair (typ n) numbers and descriptors = S.pair definition definition in
  let slot p = Q.left (Q.right (typ n) p) in
  let listener p = Q.right position (Q.left (Q.left p)) in
  let job p = Q.right position (Q.left (Q.right definition p)) in
  let key p = Q.right position (Q.right descriptors p) in
  Q.insert D.table ~params:(S.pair position (S.pair descriptors link))
    [Q.set D.occurrence_id (Q.left (first n)); Q.set D.slot (slot (first n));
     Q.set D.ordinal (slot (second n n)); Q.set D.listener_name (listener (first T.name));
     Q.set D.listener_version (listener (second T.name n)); Q.set D.job_name (job (first T.name));
     Q.set D.job_version (job (second T.name n)); Q.set D.op_key (key (first T.short_text));
     Q.set D.original_job_id (key (second T.short_text n))] ~returning:(Q.field D.id)

let record_delivery access ~occurrence ~slot ~order ~listener ~version ~job ~job_version ~key ~job_id =
  let* id = W.find access add_delivery
    ((occurrence,(Int64.of_int slot,Int64.of_int order)),
     (((listener,Int64.of_int version),(job,Int64.of_int job_version)),(key,job_id))) in
  positive id

module B = Queue_producer.Batch
module Decl = Queue_declaration
module L = Queue_lifecycle
let ensure ok = if ok then Ok () else Error Error.Invalid_data
let rec map_result f = function
  | [] -> Ok []
  | x :: xs -> let* y = f x in let* ys = map_result f xs in Ok (y :: ys)

let verify_key_owners access occurrence expected_owner slots =
  let make_key slot = match Decl.make_delivery_key occurrence ~slot with
    | Some key -> Ok (Decl.delivery_key_text key)
    | None -> Error Error.Invalid_data in
  let* keys = map_result make_key (List.init 8 Fun.id) in
  match keys with
  | [a;b;c;d;e;f;g;h] ->
      let* found = W.collect access delivery_owners (((a,b),(c,d)),((e,f),(g,h))) in
      let* expected = match expected_owner with None -> Ok []
        | Some id -> map_result (fun slot -> let* key = make_key slot in Ok (key,id)) slots in
      ensure (List.sort compare found = List.sort compare expected)
  | _ -> Error Error.Invalid_data

let state access ~job_id ~payload ~pruned ~receipt = function
  | None when pruned = Some job_id ->
      let* row = W.find_opt access live_id job_id in
      let* () = ensure (Option.is_none row) in Ok None
  | Some (live : B.present) when pruned = None && live.job_id = job_id ->
      let phase = L.phase live.lifecycle in
      let valid = match phase with
        | L.Waiting when L.attempt live.lifecycle = None ->
            not receipt && live.payload = payload && Db_time.compare (L.next live.lifecycle) (L.floor live.lifecycle) = 0
        | L.Waiting | L.Leased _ -> live.payload = payload
        | L.Terminal L.Succeeded -> live.payload = "" && receipt
        | L.Terminal _ -> live.payload = "" in
      let* () = ensure valid in Ok (Some phase)
  | _ -> Error Error.Invalid_data
