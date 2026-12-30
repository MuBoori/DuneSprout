open Framework_db
module Schedule = Framework_schedule
module P = Postgres
module W = P.Work
module Q = Query
module S = Schema
module T = Sql_type
module Producer = Queue_producer

let ( let* ) = Result.bind
let number = T.int64
let scalar = T.scalar
let pair = T.pair
let fields a b = Q.pair (Q.field a) (Q.field b)

let gates = Q.table "fw_schedule_slots_v1"
let column table name = Q.column table name number
let gate_id = column gates "slot"
let pin_a = column gates "pin_a"
let pin_b = column gates "pin_b"
let pin_c = column gates "pin_c"
let pin_d = column gates "pin_d"
let pin_e = column gates "pin_e"
let enabled = column gates "enabled"
let maintenance = column gates "maintenance"
let last_minute = column gates "last_minute"
let sequence = column gates "sequence"

let receipts = Q.table "fw_schedule_receipts_v1"
let ring_id = column receipts "ring_slot"
let receipt_slot = column receipts "schedule_slot"
let minute = column receipts "minute"
let job_id = column receipts "job_id"
let max_minute = 4223371679L
let retention = 32L

let schema =
  let numbers names = List.map (fun name -> S.column name number) names in
  let open S.Check in
  [
    S.create_table gates (S.key_column (Q.Key.unique gate_id) ::
      numbers ["pin_a";"pin_b";"pin_c";"pin_d";"pin_e"] @
      List.map (fun col -> S.Default.column col 0L) [enabled;maintenance;last_minute;sequence]);
    add (make ~name:"fw_schedule_slot_range" (and_ (value gate_id Ge 1L) (value gate_id Le 64L)));
    add (make ~name:"fw_schedule_enabled_flag" (or_ (value enabled Eq 0L) (value enabled Eq 1L)));
    add (make ~name:"fw_schedule_maintenance_flag" (or_ (value maintenance Eq 0L) (value maintenance Eq 1L)));
    add (make ~name:"fw_schedule_head_bounds"
      (or_ (and_ (value last_minute Eq 0L) (value sequence Eq 0L))
        (and_ (and_ (value last_minute Ge 0L) (value last_minute Le max_minute)) (value sequence Gt 0L))));
    S.create_table receipts (S.key_column (Q.Key.unique ring_id) ::
      numbers ["schedule_slot";"minute";"job_id"]);
    add (make ~name:"fw_schedule_ring_range" (and_ (value ring_id Ge 1L) (value ring_id Le 2048L)));
    add (make ~name:"fw_schedule_receipt_minute" (and_ (value minute Ge 0L) (value minute Le max_minute)));
    add (make ~name:"fw_schedule_receipt_job" (value job_id Gt 0L));
    S.Foreign_key.(add (required ~name:"fw_schedule_receipt_parent" receipt_slot ~parent:(Q.Key.unique gate_id)));
    S.Unique.(add (make ~name:"fw_schedule_receipt_tick_key" receipt_slot [Field minute]));
  ]

let pin declaration =
  let checksum = Schedule.checksum declaration in
  (* The seed API accepts nonnegative bigints. Four 60-bit words and one
     16-bit word preserve every bit of the offline SHA-256 pin. *)
  let word offset length = Int64.of_string ("0x" ^ String.sub checksum offset length) in
  ((word 0 15,word 15 15),((word 30 15,word 45 15),word 60 4))

let provision declaration =
  let ((a,b),((c,d),e)) = pin declaration in
  let slot = Int64.of_int (Schedule.slot declaration) in
  S.seed_int64_row gates [gate_id,slot;pin_a,a;pin_b,b;pin_c,c;pin_d,d;pin_e,e]

type 'a t = {pool:P.pool; declaration:'a Schedule.t; producer:'a Producer.t}
let bind ~pool registry declaration adapter =
  let* producer = Producer.bind ~pool registry (Schedule.job declaration) adapter in
  Ok {pool;declaration;producer}

type receipt = {minute:int64; job_id:int64}
type outcome = Disabled | Maintenance | Not_due | Window_elapsed
  | Dispatched of receipt | Already_dispatched of receipt
type observation = Recorded of receipt | Not_observed | Evidence_expired
type error = Database of Error.t | Commit_unknown of int64 option

let head =
  Q.pair (Q.pair (fields pin_a pin_b) (Q.pair (fields pin_c pin_d) (Q.field pin_e)))
    (Q.pair (fields enabled maintenance) (fields last_minute sequence))
let gate = Q.lock_key (Q.Key.unique gate_id) head
let num = scalar number
let lookup =
  Q.select receipts ~params:(pair num num) (Q.field job_id)
    ~where:(Q.and_ (Q.equal receipt_slot (Q.left (Q.param number)))
                   (Q.equal minute (Q.right num (Q.param number))))
    ~order_by:[Q.asc ring_id] ~limit:2

let snapshot =
  Q.Read.left_join ~params:num ~left_on:gate_id ~right_on:receipt_slot head (fields minute job_id)
    ~left_where:(Q.equal gate_id (Q.param number)) ~right_where:Q.all
    ~order_by:[Q.Read.Right (Q.asc minute)] ~limit:(Int64.to_int retention + 1)

let ring_entry =
  Q.find receipts ~params:num (Q.pair (fields receipt_slot minute) (Q.field job_id))
    ~where:(Q.equal ring_id (Q.param number))

let upsert_receipt =
  let tail = pair num num in
  let params = pair tail tail in
  Q.upsert_batch receipts ~params ~conflict:[Q.Upsert.Field ring_id]
    ~update:[Q.Upsert.Field minute;Q.Upsert.Field job_id] [
      Q.set ring_id (Q.left (Q.left (Q.param number)));
      Q.set receipt_slot (Q.left (Q.right num (Q.param number)));
      Q.set minute (Q.right tail (Q.left (Q.param number)));
      Q.set job_id (Q.right tail (Q.right num (Q.param number)));
    ]

let advance =
  let payload = pair num num in
  Q.update gates ~params:(pair num payload)
    [Q.set last_minute (Q.right num (Q.left (Q.param number)));
     Q.set sequence (Q.right num (Q.right num (Q.param number)))]
    ~where:(Q.equal gate_id (Q.left (Q.param number)))

let valid_minute minute = minute >= 0L && minute <= max_minute
let flag value = value = 0L || value = 1L
let slot t = Int64.of_int (Schedule.slot t.declaration)
let checked_head declaration = function
  | stored_pin,((on,paused),(last,seq)) when stored_pin = pin declaration &&
      flag on && flag paused && ((last = 0L && seq = 0L) || (valid_minute last && seq > 0L)) ->
      Ok (on,paused,last,seq)
  | _ -> Error Error.Invalid_data

let checked t access =
  let* found = W.lock access gate (slot t) in
  match found with
  | None -> Ok None
  | Some row -> Result.map Option.some (checked_head t.declaration row)

let find_receipt t access minute =
  let* found = W.collect access lookup (slot t,minute) in
  match found with
  | [] -> Ok None
  | [job_id] when job_id > 0L && Schedule.due t.declaration ~minute -> Ok (Some {minute;job_id})
  | _ -> Error Error.Invalid_data

let minute_now access =
  let* time = W.wall_now access in
  Ok (Int64.div (Db_time.to_epoch_ms time) 60_000L)

let map_result attempted = function
  | Ok value -> Ok value
  | Error Error.Commit_unknown -> Error (Commit_unknown attempted)
  | Error error -> Error (Database error)

let occurrence t minute =
  let key = Printf.sprintf "%s:%Ld" (Schedule.checksum t.declaration) minute in
  let digest = Digestif.SHA256.(to_hex (digest_string key)) in
  Producer.operation_id (String.sub digest 0 32)

type 'id identified_error =
  | Installation_changed
  | Identified_error of { identity:'id option; cause:error }

exception Marker_changed

let run_identified t ~identify ~same =
  let attempted = ref None and elapsed = ref false and identity = ref None in
  let execute work =
    let join f = W.with_access ~pool:t.pool work f in
    let* gate = join (checked t) in
    let* observed = join identify in
    identity := Some observed;
    let outcome = match gate with
    | None | Some (0L,_,_,_) -> Ok Disabled
    | Some (_,1L,_,_) -> Ok Maintenance
    | Some (_,_,last,seq) ->
        let* current = join minute_now in
        if not (Schedule.covers t.declaration ~minute:current) then Error Error.Invalid_config
        else if seq > 0L && current < last then Error Error.Invalid_data
        else if seq > 0L && current = last then (
          let* seen = join (fun a -> find_receipt t a current) in
          match seen with Some seen -> Ok (Already_dispatched seen) | None -> Error Error.Invalid_data)
        else if not (Schedule.due t.declaration ~minute:current) then Ok Not_due
        else if seq = Int64.max_int then Error Error.Invalid_data
        else
          Producer.with_admission t.producer ~work @@ fun admission ->
          let* after_queue_lock = join minute_now in
          if after_queue_lock < current then Error Error.Invalid_data
          else if after_queue_lock <> current then (elapsed := true; Error Error.Timeout)
          else
            let* operation = occurrence t current in
            let delay = Result.get_ok (Producer.delay 0L) in
            let* payload = Schedule.payload t.declaration
              |> Result.map_error (fun _ -> Error.Invalid_config) in
            attempted := Some current;
            let* job = Producer.enqueue t.producer admission ~work operation ~delay payload in
            let receipt = {minute=current;job_id=Producer.job_id_to_int64 job} in
            join (fun access ->
              let ring = Int64.add (Int64.mul (Int64.pred (slot t)) retention)
                (Int64.succ (Int64.rem seq retention)) in
              let* existing = W.find_opt access ring_entry ring in
              let* () = match existing with
                | None when seq < retention -> Ok ()
                | Some ((owner,previous),job) when seq >= retention && owner = slot t &&
                    previous < current && job > 0L -> Ok ()
                | _ -> Error Error.Invalid_data in
              let* written = W.upsert_batch access upsert_receipt [((ring,slot t),(current,receipt.job_id))] in
              if written <> 1 then Error Error.Invalid_data else
              let* advanced = W.exec access advance (slot t,(current,Int64.succ seq)) in
              if advanced <> 1 then Error Error.Invalid_data else Ok (Dispatched receipt)) in
    let* outcome = outcome in
    let* verified = join identify in
    if same observed verified then Ok (observed, outcome) else raise Marker_changed in
  match P.Unit_of_work.run (P.unit_of_work t.pool) execute with
  | exception Marker_changed -> Error Installation_changed
  | Error Error.Timeout when !elapsed ->
      (match !identity with
       | Some observed -> Ok (observed, Window_elapsed)
       | None -> Error (Identified_error {identity=None;cause=Database Error.Timeout}))
  | other -> Result.map_error (fun cause -> Identified_error {identity = !identity;cause})
      (map_result !attempted other)

let run t =
  match run_identified t ~identify:(fun _ -> Ok ()) ~same:(fun () () -> true) with
  | Ok ((), outcome) -> Ok outcome
  | Error (Identified_error {cause;_}) -> Error cause
  | Error Installation_changed -> Error (Database Error.Conflict)

let scan_receipts declaration minute rows =
    match rows with
    | [] -> Ok Not_observed
    | (stored,_) :: _ ->
        let* _,_,last,seq = checked_head declaration stored in
        let rec scan previous observed = function
          | [] when previous = last -> Ok observed
          | (head,Some (tick,job_id)) :: rest when head = stored && tick > previous &&
              valid_minute tick && job_id > 0L && Schedule.due declaration ~minute:tick ->
              let observed = if tick = minute then Recorded {minute;job_id} else observed in
              scan tick observed rest
          | _ -> Error Error.Invalid_data in
        match rows with
        | [(_,None)] when seq = 0L -> Ok Not_observed
        | (_,Some (first,_)) :: _ when seq > 0L &&
            List.length rows = Int64.to_int (Int64.min seq retention) ->
            let initial = if seq > retention && minute < first then Evidence_expired else Not_observed in
            scan (-1L) initial rows
        | _ -> Error Error.Invalid_data

let observe ~pool declaration ~minute =
  let view = P.Read_router.create ~primary:pool ~standby:pool in
  let observed =
    if not (valid_minute minute && Schedule.covers declaration ~minute) then Error Error.Invalid_data else
    let* rows = P.Read_router.collect view snapshot (Int64.of_int (Schedule.slot declaration)) in
    scan_receipts declaration minute rows in
  map_result None observed

let observe_identified ~pool declaration ~minute ~admission ~params ~admit =
  let view = P.Read_router.create ~primary:pool ~standby:pool in
  let observed =
    if not (valid_minute minute && Schedule.covers declaration ~minute) then Error Error.Invalid_data else
    let* identity, rows = P.Read_router.collect_if view ~admission ~params ~admit snapshot
      (Int64.of_int (Schedule.slot declaration)) in
    match rows with
    | None -> Ok (identity, None)
    | Some rows ->
        let* outcome = scan_receipts declaration minute rows in
        Ok (identity, Some outcome) in
  map_result None observed

let status t ~minute = observe ~pool:t.pool t.declaration ~minute
