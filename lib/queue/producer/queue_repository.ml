open Framework_db
module Q = Query
module S = Sql_type
module C = Queue_storage.Columns
module W = Postgres.Work
module L = Queue_lifecycle

let ( let* ) = Result.bind
let number = S.int64
let time = Db_time.scalar
let key_type = C.operation_key
let name_type = C.job_name
let payload_type = C.payload
let typ = S.scalar
let fields a b = Q.pair (Q.field a) (Q.field b)
let param_left t = Q.left (Q.param t)
let param_right first second = Q.right (typ first) (Q.param second)
let capacity = 4096L

module Gate = struct
  open C.Gate
  let lock = Q.lock_key (Q.Key.unique gate_key) (fields physical floor_ms)
  let saved = S.pair (typ number) (typ time)
  let expected = S.pair (typ number) (typ number)
  let advance = Q.update table ~params:(S.pair saved expected)
    [Q.set physical (Q.left (param_left number)); Q.set floor_ms (Q.left (param_right number time))]
    ~where:(Q.and_ (Q.equal gate_key (Q.right saved (param_left number)))
              (Q.equal physical (Q.right saved (param_right number number))))

  let acquire access =
    let* gate = W.lock access lock 1L in
    match gate with
    | Some (physical, floor) when physical >= 0L && physical <= capacity -> Ok (physical, floor)
    | _ -> Error Error.Invalid_data

  let charge access ~physical ~added now =
    let* changed = W.exec access advance ((Int64.add physical added, now), (1L, physical)) in
    if changed = 1 then Ok () else Error Error.Invalid_data
end

open C.Job

let locate = Q.find table ~params:(typ key_type) (Q.field id) ~where:(Q.equal op_key (Q.param key_type))
let by_id = Q.find table ~params:(typ number) (Q.field id) ~where:(Q.equal id (Q.param number))
let lock = Q.lock_key (Q.Key.identity id)
  (Q.pair (Q.pair (fields op_key job_name) (fields version payload))
     (Q.pair (fields active state) (Q.pair (fields attempt reason) (fields floor_ms next_ms))))

type row = { id : int64; key : string; name : string; version : int64; payload : string; lifecycle : L.t }

let lookup access operation_id =
  let* found = W.find_opt access locate operation_id in
  match found with
  | None -> Ok None
  | Some id ->
      let* locked = W.lock access lock id in
      match locked with
      | Some (((key, name), (version, payload)), ((active, state_code), ((attempts, reason), (floor_ms, next_ms))))
        when id > 0L && String.equal key operation_id ->
          let* lifecycle = L.restore { active; state_code; attempts; reason; floor_ms; next_ms }
            |> Result.map_error (fun _ -> Error.Invalid_data) in
          Ok (Some {id; key; name; version; payload; lifecycle})
      | _ -> Error Error.Invalid_data

(* The waiting row uses the same int64 zero for state, attempt, reason and the
   inert lock column. Each descriptor is checked against its column by Query. *)
let identity = S.pair (typ key_type) (typ name_type)
let body = S.pair (typ number) (typ payload_type)
let counters = S.pair (typ number) (typ number)
let flags = S.pair (typ S.bool) counters
let times = S.pair (typ time) (typ time)
let initial_params = S.pair identity (S.pair body (S.pair flags times))

type ('p,'q) lift = {apply : 'a. ('p,'a) Q.param -> ('q,'a) Q.param}

let assignments lift =
  let body_param p = Q.right identity (Q.left p) in
  let trailing p = Q.right identity (Q.right body p) in
  let flag p = trailing (Q.left p) in
  let timestamp p = trailing (Q.right flags p) in
  let status p = flag (Q.right (typ S.bool) p) in
  let zero = status (param_right number number) in
  (* [lift] is supplied as a locally polymorphic record to share the field
     layout with the extra destination parameter in the routed statement. *)
  [Q.set op_key (lift.apply (Q.left (param_left key_type)));
   Q.set job_name (lift.apply (Q.left (param_right key_type name_type)));
   Q.set version (lift.apply (body_param (param_left number)));
   Q.set payload (lift.apply (body_param (param_right number payload_type)));
   Q.set active (lift.apply (flag (param_left S.bool)));
   Q.set state (lift.apply (status (param_left number)));
   Q.set attempt (lift.apply zero); Q.set reason (lift.apply zero);
   Q.set lock_slot (lift.apply zero);
   Q.set floor_ms (lift.apply (timestamp (param_left time)));
   Q.set next_ms (lift.apply (timestamp (param_right time time)))]

let insert =
  Q.insert_if_absent table ~conflict:(Q.Key.unique op_key)
    ~params:initial_params (assignments {apply=Fun.id}) ~returning:(Q.field id)

module Routes = Queue_storage.Routing
module D = Queue_declaration

let insert_routed =
  Q.insert_if_absent table ~conflict:(Q.Key.unique op_key)
    ~params:(S.pair initial_params (typ Routes.scalar))
    (assignments {apply=Q.left} @ [Q.set Routes.queue (Q.right initial_params (Q.param Routes.scalar))])
    ~returning:(Q.field id)

let create_row access ~destination ~operation_id ~job ~payload ~active ~state ~floor ~next =
  let args = ((operation_id, D.name job),
    ((D.Storage.version job, payload), ((active, (state,0L)), (floor, next)))) in
  let* id = match D.routing job, destination with
    | None, None -> W.find_opt access insert args
    | Some routing, Some queue when List.mem queue routing.allowed ->
        W.find_opt access insert_routed (args,D.Queue.to_string queue)
    | _ -> Error Error.Invalid_config in
  match id with Some id when id > 0L -> Ok id | _ -> Error Error.Invalid_data

let create ?destination access ~operation_id ~job ~payload ~floor ~next =
  create_row access ~destination ~operation_id ~job ~payload ~active:true ~state:0L ~floor ~next

let create_stage ?destination access ~operation_id ~job ~payload ~floor =
  let stage = L.store (L.staged ~floor) in
  create_row access ~destination ~operation_id ~job ~payload ~active:stage.active ~state:stage.state_code
    ~floor:stage.floor_ms ~next:stage.next_ms

let stop_waiting_row =
  let status = S.pair (typ S.bool) (typ number) in
  let timing = S.pair (typ time) (typ time) in
  let terminal = S.pair status (S.pair (typ number) (typ payload_type)) in
  let values = S.pair terminal timing in
  let exact = S.pair (typ number) (S.pair (typ number) (typ number)) in
  let state_param p = Q.left (Q.left (Q.left p)) in
  let data_param p = Q.left (Q.left (Q.right status p)) in
  let timing_param p = Q.left (Q.right terminal p) in
  let previous_param p = Q.right values (Q.right (typ number) p) in
  Q.update table ~params:(S.pair values exact)
    [Q.set active (state_param (param_left S.bool)); Q.set state (state_param (param_right S.bool number));
     Q.set reason (data_param (param_left number)); Q.set payload (data_param (param_right number payload_type));
     Q.set floor_ms (timing_param (param_left time)); Q.set next_ms (timing_param (param_right time time))]
    ~where:(Q.and_ (Q.equal id (Q.right values (param_left number)))
      (Q.and_ (Q.equal state (previous_param (param_left number)))
        (Q.equal attempt (previous_param (param_right number number)))))

let stop_waiting access row next =
  let before = L.store row.lifecycle and after = L.store next in
  if not (L.is_stopped next) || before.attempts <> after.attempts
  then Error Error.Invalid_data else
  let args = ((((after.active,after.state_code), (after.reason,"")), (after.floor_ms,after.next_ms)),
              (row.id,(before.state_code,before.attempts))) in
  let* changed = W.exec access stop_waiting_row args in
  if changed = 1 then Ok () else Error Error.Invalid_data
