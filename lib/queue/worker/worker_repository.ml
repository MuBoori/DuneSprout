open Framework_db
module L = Queue_lifecycle
module Q = Query
module S = Sql_type
module W = Postgres.Work
module C = Queue_storage.Columns
module J = C.Job

let ( let* ) = Result.bind
let fields a b = Q.pair (Q.field a) (Q.field b)
let pair a b = S.pair (S.scalar a) (S.scalar b)
let first scalar = Q.left (Q.param scalar)
let second a b = Q.right (S.scalar a) (Q.param b)
let number = S.int64
let time = Db_time.scalar

let projection =
  Q.pair (Q.pair (fields J.id J.op_key) (fields J.job_name J.version))
    (Q.pair (Q.field J.payload)
       (Q.pair (fields J.active J.state) (Q.pair (fields J.attempt J.reason) (fields J.floor_ms J.next_ms))))

let due =
  let descriptor = pair C.job_name number in
  let selector left = Q.left left and eligibility right = Q.right descriptor right in
  Q.first_available ~table:J.table ~params:(S.pair descriptor (pair S.bool time)) (Q.field J.id)
    ~where:(Q.and_ (Q.and_ (Q.equal J.job_name (selector (first C.job_name)))
                             (Q.equal J.version (selector (second C.job_name number))))
              (Q.and_ (Q.equal J.active (eligibility (first S.bool)))
                 (Q.at_or_before J.next_ms (eligibility (second S.bool time)))))
    ~order_by:[Q.asc J.next_ms; Q.asc J.id]

let due_held =
  let descriptor = pair C.job_name number in
  let eligible = pair number time in
  let selector p = Q.left p and condition p = Q.right descriptor p in
  Q.first_available ~table:J.table ~params:(S.pair descriptor eligible) (Q.field J.id)
    ~where:(Q.and_
      (Q.and_ (Q.equal J.job_name (selector (first C.job_name)))
         (Q.equal J.version (selector (second C.job_name number))))
      (Q.and_ (Q.equal J.state (condition (first number)))
         (Q.at_or_before J.next_ms (condition (second number time)))))
    ~order_by:[Q.asc J.next_ms; Q.asc J.id]

module Routes = Queue_storage.Routing

let named_due mode scalar =
  let descriptor = pair C.job_name number in
  let destination = S.scalar Routes.scalar in
  let identity p = Q.left p and routed p = Q.right descriptor p in
  let eligibility p = routed (Q.right destination p) in
  Q.first_available ~table:J.table
    ~params:(S.pair descriptor (S.pair destination (pair scalar time))) (Q.field J.id)
    ~where:(Q.and_
      (Q.and_ (Q.equal J.job_name (identity (first C.job_name)))
              (Q.equal J.version (identity (second C.job_name number))))
      (Q.and_ (Q.equal Routes.queue (routed (first Routes.scalar)))
        (Q.and_ (Q.equal mode (eligibility (first scalar)))
                (Q.at_or_before J.next_ms (eligibility (second scalar time))))))
    ~order_by:[Q.asc J.next_ms; Q.asc J.id]

let named_waiting = named_due J.active S.bool
let named_held = named_due J.state number

let by_operation = Q.lock_key (Q.Key.unique J.op_key) projection
let by_id = Q.lock_key (Q.Key.identity J.id) projection

type row = {id:int64; key:string; name:string; version:int64; payload:string; state:L.t}
let decode (((id, key), (name, version)),
            (payload, ((active, state_code), ((attempts, reason), (floor_ms, next_ms))))) =
  let* state = L.restore {active; state_code; attempts; reason; floor_ms; next_ms}
    |> Result.map_error (fun _ -> Error.Invalid_data) in
  if id <= 0L then Error Error.Invalid_data else Ok {id; key; name; version; payload; state}

let change =
  let flags = pair S.bool number and counters = pair number number and times = pair time time in
  let values = S.pair (S.pair flags counters) (S.pair times (S.scalar C.payload)) in
  let flag p = Q.left (Q.left (Q.left p)) and counter p = Q.left (Q.left (Q.right flags p)) in
  let timing p = Q.left (Q.right (S.pair flags counters) (Q.left p)) in
  let body = Q.left (Q.right (S.pair flags counters) (Q.right times (Q.param C.payload))) in
  let guard p = Q.right values p in
  let expected = S.pair (S.scalar number) counters in
  Q.update J.table ~params:(S.pair values expected)
    [Q.set J.active (flag (first S.bool)); Q.set J.state (flag (second S.bool number));
     Q.set J.attempt (counter (first number)); Q.set J.reason (counter (second number number));
     Q.set J.floor_ms (timing (first time)); Q.set J.next_ms (timing (second time time));
     Q.set J.payload body]
    ~where:(Q.and_ (Q.equal J.id (guard (first number)))
      (Q.and_ (Q.equal J.state (guard (Q.right (S.scalar number) (first number))))
         (Q.equal J.attempt (guard (Q.right (S.scalar number) (second number number))))))

let persist access row next =
  let before = L.store row.state and after = L.store next in
  let payload = if after.active then row.payload else "" in
  let args = ((((after.active, after.state_code), (after.attempts, after.reason)),
               ((after.floor_ms, after.next_ms), payload)),
              (row.id, (before.state_code, before.attempts))) in
  let* count = W.exec access change args in
  if count = 1 then Ok () else Error Error.Invalid_data
