open Framework_db
module D = Queue_declaration
module L = Queue_lifecycle
module Q = Query
module W = Postgres.Work
module S = Schema
module T = Sql_type

let ( let* ) = Result.bind
let table = Q.table "fw_job_execution_mutex_v1"
let number = T.int64
let time = Db_time.scalar
let column name = Q.column table name number
let slot = column "slot"
let job = column "owner_job"
let generation = column "generation"
let floor = Q.column table "floor_ms" time
let expires = Q.column table "expires_ms" time
let pin_a = column "pin_a"
let pin_b = column "pin_b"
let pin_c = column "pin_c"
let pin_d = column "pin_d"
let pin_e = column "pin_e"
let pin_names = ["pin_a";"pin_b";"pin_c";"pin_d";"pin_e"]
let key = Q.Key.unique slot
let zero = Result.get_ok (Db_time.of_epoch_ms 0L)

let schema =
  let open S.Check in
  [S.create_table table (S.key_column key :: List.map (fun name -> S.column name number) pin_names @
    [S.Default.column job 0L; S.Default.column generation 0L;
     S.Default.column floor zero; S.Default.column expires zero]);
   add (make ~name:"fw_execution_mutex_slot_range" (and_ (value slot Ge 1L) (value slot Le 64L)));
   add (make ~name:"fw_execution_mutex_shape"
     (or_ (and_ (and_ (value job Eq 0L) (value generation Eq 0L)) (value expires Eq zero))
         (and_ (and_ (value job Gt 0L)
                      (and_ (value generation Ge 1L) (value generation Le 3L)))
               (columns expires Gt floor))))]

type pin = (int64 * int64) * (int64 * (int64 * int64))
type binding = { slot:int64; pin:pin }
type state = { job:int64; generation:int64; floor:Db_time.t; expires:Db_time.t }

let binding job =
  Option.map (fun slot ->
    let material = Printf.sprintf "framework-execution-mutex-v1:%s:%d:%d" (D.name job) (D.version job) slot in
    let digest = Digestif.SHA256.(to_hex (digest_string material)) in
    let part offset length = Int64.of_string ("0x" ^ String.sub digest offset length) in
    {slot=Int64.of_int slot;pin=((part 0 15,part 15 15),(part 30 15,(part 45 15,part 60 4)))})
    (D.execution_slot job)

let provision job =
  match binding job with
  | None -> Error D.Invalid_declaration
  | Some {slot=number;pin=((a,b),(c,(d,e)))} ->
      Ok (S.seed_int64_row table [slot,number;pin_a,a;pin_b,b;pin_c,c;pin_d,d;pin_e,e])

let fields a b = Q.pair (Q.field a) (Q.field b)
let read = Q.lock_key key
    (Q.pair (Q.pair (fields pin_a pin_b) (Q.pair (Q.field pin_c) (fields pin_d pin_e)))
      (Q.pair (fields job generation) (fields floor expires)))

let lock access binding =
  let* found = W.lock access read binding.slot in
  match found with
  | Some (pin, ((job,generation),(floor,expires))) when pin = binding.pin ->
      let distance = Int64.sub (Db_time.to_epoch_ms expires) (Db_time.to_epoch_ms floor) in
      if (job = 0L && generation = 0L && expires = zero) ||
         (job > 0L && generation >= 1L && generation <= 3L && distance > 0L && distance <= L.lease_ms)
      then Ok (binding,{job;generation;floor;expires})
      else Error Error.Invalid_data
  | _ -> Error Error.Invalid_config

let check_clock (_,state) now =
  if Db_time.compare now state.floor < 0 then Error Error.Invalid_data else Ok ()

let busy (_,state) now = state.job > 0L && Db_time.compare state.expires now > 0
let same_job (_,state) id = state.job = id

let owns (_,state) id lease =
  let stored = L.store lease in
  match L.phase lease with
  | L.Leased _ -> state.job = id && state.generation = stored.attempts &&
      state.floor = stored.floor_ms && state.expires = stored.next_ms
  | _ -> false

let num = T.scalar number
let owner = T.pair num num
let times = T.pair (T.scalar time) (T.scalar time)
let state = T.pair owner times
let change =
  let parameters = T.pair num state in
  let next p = Q.right num p in
  let identity p = next (Q.left p) and validity p = next (Q.right owner p) in
  Q.update table ~params:parameters [
    Q.set job (identity (Q.left (Q.param number)));
    Q.set generation (identity (Q.right num (Q.param number)));
    Q.set floor (validity (Q.left (Q.param time)));
    Q.set expires (validity (Q.right (T.scalar time) (Q.param time)))]
    ~where:(Q.equal slot (Q.left (Q.param number)))

let persist access (binding,_) id lease =
  let stored = L.store lease in
  let next = match L.phase lease with
    | L.Leased _ -> {job=id;generation=stored.attempts;floor=stored.floor_ms;expires=stored.next_ms}
    | _ -> {job=0L;generation=0L;floor=stored.floor_ms;expires=zero} in
  let* count = W.exec access change
      (binding.slot,((next.job,next.generation),(next.floor,next.expires))) in
  if count <> 1 then Error Error.Invalid_data else
  let* _, checked = lock access binding in
  if checked = next then Ok () else Error Error.Invalid_data
