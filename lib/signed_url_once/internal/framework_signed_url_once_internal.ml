open Framework_db
module Q = Query
module W = Postgres.Work
module S = Sql_type

let ( let* ) = Result.bind
let invalid = Error Error.Invalid_data
let sweep_limit = 8
let max_capacity = 65536
let max_slots = 64
(* Latest second whose millisecond value is a valid database time. *)
let max_expiry_s = 253402300799L

let gate = Q.table "fw_signed_url_gate"
let consumed = Q.table "fw_signed_url_consumed"
let num = S.int64
let time = Db_time.scalar
let text = S.text ~max_bytes:43 ()
let slot = Q.column gate "slot" num
let occupied = Q.column gate "occupied" num
let capacity = Q.column gate "capacity" num
let floor = Q.column gate "floor_ms" time
let owner = Q.column consumed "slot" num
let digest = Q.column consumed "digest" text
let expires = Q.column consumed "expires_ms" time
let slot_key = Q.Key.unique slot
let digest_key = Q.Key.unique digest
let typ = S.scalar
let pair = S.pair
let param = Q.param

let gate_row = Q.pair (Q.field occupied) (Q.pair (Q.field capacity) (Q.field floor))
let read_gate = Q.find gate ~params:(typ num) gate_row ~where:(Q.equal slot (param num))
let lock_gate = Q.lock_key slot_key gate_row
let due = Q.select consumed ~params:(pair (typ num) (typ time)) (Q.field digest)
    ~where:(Q.and_ (Q.equal owner (Q.left (param num)))
              (Q.at_or_before expires (Q.right (typ num) (param time))))
    ~order_by:[Q.asc expires; Q.asc digest] ~limit:sweep_limit
let delete_due = Q.delete consumed ~params:(pair (typ text) (pair (typ num) (typ time)))
    ~where:(Q.and_ (Q.equal digest (Q.left (param text)))
              (Q.and_ (Q.equal owner (Q.right (typ text) (Q.left (param num))))
                 (Q.at_or_before expires (Q.right (typ text) (Q.right (typ num) (param time))))))
let consumed_digest = Q.find consumed ~params:(typ text) (Q.field digest) ~where:(Q.equal digest (param text))
let insert = Q.insert_if_absent consumed ~conflict:digest_key
    ~params:(pair (typ num) (pair (typ text) (typ time)))
    [Q.set owner (Q.left (param num));
     Q.set digest (Q.right (typ num) (Q.left (param text)));
     Q.set expires (Q.right (typ num) (Q.right (typ text) (param time)))]
    ~returning:(Q.field digest)
let update_gate = Q.update gate ~params:(pair (typ num) (pair (typ time) (typ num)))
    [Q.set occupied (Q.left (param num));
     Q.set floor (Q.right (typ num) (Q.left (param time)))]
    ~where:(Q.equal slot (Q.right (typ num) (Q.right (typ time) (param num))))

type store = { pool : Postgres.pool; slots : (string * int64) list }
type outcome = Admitted | Replayed | Expired | Full

let valid_gate = function
  | Some (count, (cap, _)) when cap >= 1L && cap <= Int64.of_int max_capacity && count >= 0L && count <= cap -> Ok ()
  | _ -> Error Error.Invalid_config

let distinct l = List.length (List.sort_uniq compare l) = List.length l

let store pool ~slots =
  let names = List.map fst slots and ids = List.map snd slots in
  if slots = [] || List.compare_length_with slots max_slots > 0 || not (distinct names) ||
     not (distinct ids) || List.exists (fun id -> id < 0L) ids ||
     List.exists (fun n -> n = "" || String.length n > 128) names
  then Error Error.Invalid_config else
  let* () = Postgres.use pool (fun s ->
    List.fold_left (fun acc id ->
      let* () = acc in
      let* row = Postgres.find_opt s read_gate id in
      valid_gate row) (Ok ()) ids) in
  Ok {pool; slots}

let slot_of t ~purpose = List.assoc_opt purpose t.slots

let exactly_one n = if n = 1 then Ok () else invalid

let consume t ~slot:id ~digest:value ~expires:exp_s =
  if String.length value <> 43 || exp_s < 0L || exp_s > max_expiry_s ||
     not (List.exists (fun (_, s) -> Int64.equal s id) t.slots) then invalid else
  let* deadline = Db_time.of_epoch_ms (Int64.mul exp_s 1000L) in
  Postgres.Unit_of_work.run (Postgres.unit_of_work t.pool) (fun work ->
    W.with_access ~pool:t.pool work (fun a ->
      let* row = W.lock a lock_gate id in
      let* count, (cap, floor_ms) = match row with
        | Some ((count, (cap, _)) as r) when count >= 0L && count <= cap -> Ok r
        | Some _ -> invalid
        | None -> Error Error.Invalid_config in
      (* Database time after the gate lock is authoritative; it never regresses. *)
      let* now = W.wall_now a in
      if Db_time.compare now floor_ms < 0 then invalid else
      if Db_time.compare now deadline >= 0 then Ok Expired else
      let* due_rows = W.collect a due (id, now) in
      let removed = List.length due_rows in
      if Int64.of_int removed > count then invalid else
      let* () = List.fold_left (fun acc d ->
        let* () = acc in
        let* affected = W.exec a delete_due (d, (id, now)) in
        exactly_one affected) (Ok ()) due_rows in
      let count = Int64.sub count (Int64.of_int removed) in
      (* Replay takes precedence over capacity; the insert conflict below remains
         the backstop for a digest committed by a concurrent slot. *)
      let* existing = W.find_opt a consumed_digest value in
      let* outcome, count =
        if Option.is_some existing then Ok (Replayed, count) else
        if count >= cap then Ok (Full, count) else
        let* inserted = W.find_opt a insert (id, (value, deadline)) in
        match inserted with
        | None -> Ok (Replayed, count)
        | Some stored when String.equal stored value -> Ok (Admitted, Int64.succ count)
        | Some _ -> invalid in
      (* Full and Replayed still persist a completed sweep and the floor advance. *)
      let* affected = W.exec a update_gate (count, (now, id)) in
      let* () = exactly_one affected in
      Ok outcome))

let seed_slot ~slot:id ~capacity:cap =
  if cap < 1 || cap > max_capacity then invalid_arg "Framework_signed_url_once.Migration.seed_slot capacity";
  if id < 0L then invalid_arg "Framework_signed_url_once.Migration.seed_slot slot";
  Schema.seed_int64_row gate [slot, id; occupied, 0L; capacity, Int64.of_int cap]
