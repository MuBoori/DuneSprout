module Time = Framework_db.Db_time

type generation = First | Second | Third
type quarantine_reason = Invalid_payload | Invalid_record
type stored = {
  active : bool; state_code : int64; attempts : int64; reason : int64;
  floor_ms : Time.t; next_ms : Time.t;
}
type terminal = Succeeded | Rejected | Exhausted | Quarantined of quarantine_reason
type phase = Waiting | Leased of generation | Terminal of terminal
type state = Dormant | Ready | After_first | After_second | Held of generation | Stopped of generation option | Ended of generation option * terminal
type t = {state : state; floor : Time.t; next : Time.t}
type action = Renew | Record_effect | Finish | Reject | Retry
type claim = Ineligible | Claimed of t * generation | Spent of t
type outcome = Lost | Expired of t | Applied of t
type error = Clock_regression | Invalid_time | Invalid_state

let ( let* ) = Result.bind
let waiting ~floor ~available =
  if Time.compare available floor < 0 then Error Invalid_time
  else Ok {state = Ready; floor; next = available}

let staged_until = Result.get_ok (Time.of_epoch_ms 253402300799999L)
let staged ~floor = {state=Dormant; floor; next=staged_until}
let is_staged t = t.state = Dormant
let is_stopped t = match t.state with Stopped _ -> true | _ -> false

let phase t = match t.state with
  | Dormant | Ready | After_first | After_second -> Waiting
  | Held generation -> Leased generation
  | Stopped _ -> Terminal Rejected
  | Ended (_, reason) -> Terminal reason
type archived_phase = Archived_success | Archived_failure | Archived_stop

let archived_phase t = match t.state, phase t with
  | Stopped _,_ -> Some Archived_stop
  | _,Terminal Succeeded -> Some Archived_success
  | _,Terminal _ -> Some Archived_failure
  | _,(Waiting | Leased _) -> None

let attempt t = match t.state with
  | Dormant | Ready -> None
  | After_first -> Some First
  | After_second -> Some Second
  | Held g -> Some g
  | Stopped generation | Ended (generation, _) -> generation
let floor t = t.floor
let next t = t.next
let at now state = {state; floor = now; next = now}
let after now ms state =
  let convert x = Result.map_error (fun _ -> Invalid_time) x in
  let* span = convert (Time.span_ms ms) in
  let* next = convert (Time.add now span) in
  Ok {state; floor = now; next}
let lease_ms = 30000L
let handler_deadline_ms = 20000L
let backoff_ms = 1000L, 5000L
let lease now gen = after now lease_ms (Held gen)
let clock now t = if Time.compare now t.floor < 0 then Error Clock_regression else Ok ()
let end_job now generation reason = after now 604800000L (Ended (generation, reason))
let activate ~now t =
  if not (is_staged t) then Error Invalid_state else
  let* () = clock now t in
  Ok (at now Ready)

let stop ~now t =
  let* () = clock now t in
  after now 604800000L (Stopped (attempt t))

let stop_staged ~now t =
  if is_staged t then stop ~now t else Error Invalid_state

let stop_waiting ~now t =
  match t.state with
  | Ready | After_first | After_second -> stop ~now t
  | Dormant | Held _ | Stopped _ | Ended _ -> Error Invalid_state

let claim ~now t =
  let* () = clock now t in
  let grant generation =
    Result.map (fun state -> Claimed (state, generation)) (lease now generation) in
  if Time.compare now t.next < 0 then Ok Ineligible else
  match t.state with
  | Ready -> grant First
  | After_first | Held First -> grant Second
  | After_second | Held Second -> grant Third
  | Held Third -> Result.map (fun t -> Spent t) (end_job now (Some Third) Exhausted)
  | Dormant | Stopped _ | Ended _ -> Ok Ineligible

let act ~generation ~now action t =
  match t.state with
  | Held current when current = generation ->
      let* () = clock now t in
      if Time.compare now t.next >= 0 then
        (match current with
         | Third -> Result.map (fun t -> Expired t) (end_job now (Some Third) Exhausted)
         | First -> Ok (Expired (at now After_first))
         | Second -> Ok (Expired (at now After_second)))
      else
        let applied = Result.map (fun state -> Applied state) in
        (match action with
         | Renew -> applied (lease now current)
         | Record_effect -> Ok (Applied {t with floor=now})
         | Finish -> applied (end_job now (Some current) Succeeded)
         | Reject -> applied (end_job now (Some current) Rejected)
         | Retry -> match current with
           | First -> applied (after now (fst backoff_ms) (After_first))
           | Second -> applied (after now (snd backoff_ms) (After_second))
           | Third -> applied (end_job now (Some Third) Exhausted))
  | Held _ | Dormant | Ready | After_first | After_second | Stopped _ | Ended _ -> Ok Lost

let quarantine ~now reason t =
  let* () = clock now t in
  match t.state with
  | Dormant | Stopped _ | Ended _ -> Error Invalid_state
  | Ready | After_first | After_second | Held _ ->
      end_job now (attempt t) (Quarantined reason)

let store t =
  let state_code, active, reason = match t.state, phase t with
    | Dormant, _ -> 5L, false, 0L
    | Stopped _, _ -> 6L, false, 1L
    | _, Waiting -> 0L, true, 0L
    | _, Leased _ -> 1L, true, 0L
    | _, Terminal Succeeded -> 2L, false, 0L
    | _, Terminal Rejected -> 3L, false, 1L
    | _, Terminal Exhausted -> 3L, false, 2L
    | _, Terminal (Quarantined Invalid_payload) -> 4L, false, 3L
    | _, Terminal (Quarantined Invalid_record) -> 4L, false, 4L in
  let attempts = match attempt t with
    | None -> 0L | Some First -> 1L | Some Second -> 2L | Some Third -> 3L in
  {state_code; active; reason; attempts; floor_ms=t.floor; next_ms=t.next}

let restore row =
  let* generation = match row.attempts with
    | 0L -> Ok None | 1L -> Ok (Some First) | 2L -> Ok (Some Second)
    | 3L -> Ok (Some Third) | _ -> Error Invalid_state in
  let* state = match row.active, row.state_code, generation, row.reason with
    | false, 5L, None, 0L -> Ok Dormant
    | false, 6L, (None | Some First | Some Second), 1L -> Ok (Stopped generation)
    | true, 0L, None, 0L -> Ok Ready
    | true, 0L, Some First, 0L -> Ok After_first
    | true, 0L, Some Second, 0L -> Ok After_second
    | true, 1L, Some g, 0L -> Ok (Held g)
    | false, 2L, Some g, 0L -> Ok (Ended (Some g, Succeeded))
    | false, 3L, Some g, 1L -> Ok (Ended (Some g, Rejected))
    | false, 3L, Some Third, 2L -> Ok (Ended (Some Third, Exhausted))
    | false, 4L, g, 3L -> Ok (Ended (g, Quarantined Invalid_payload))
    | false, 4L, g, 4L -> Ok (Ended (g, Quarantined Invalid_record))
    | _ -> Error Invalid_state in
  let distance = Int64.sub (Time.to_epoch_ms row.next_ms) (Time.to_epoch_ms row.floor_ms) in
  let valid = match state with
    | Dormant -> Time.compare row.next_ms staged_until = 0 && distance >= 0L
    | Ready -> distance >= 0L
    | After_first -> distance = 0L || distance = fst backoff_ms
    | After_second -> distance = 0L || distance = snd backoff_ms
    | Held _ -> distance > 0L && distance <= lease_ms
    | Stopped _ | Ended _ -> distance >= 604800000L in
  if valid then Ok {state; floor=row.floor_ms; next=row.next_ms} else Error Invalid_time
