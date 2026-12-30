open Framework_db
module Q = Query
module W = Postgres.Work
module S = Sql_type

type decision = Admitted | Exhausted of int

type policy = {
  generation : int64;
  capacity : int;
  width_ms : int64;
  global_limit : int;
  peer_limit : int;
  identifier_limit : int;
  sweep_size : int;
}

let ( let* ) = Result.bind

let observe ~floor sample =
  if Db_time.compare sample floor < 0 then Error Error.Invalid_data else Ok sample

let window_end ~width_ms sample =
  let* span = Db_time.span_ms width_ms in
  let n = Db_time.to_epoch_ms sample in
  let* start = Db_time.of_epoch_ms (Int64.sub n (Int64.rem n width_ms)) in
  Db_time.add start span

let expired ~now ending = Db_time.compare ending now <= 0

let retry_seconds ~now ending =
  (* Both checked epoch times and the ceiling adjustment fit in int64. *)
  let remaining = Int64.sub (Db_time.to_epoch_ms ending) (Db_time.to_epoch_ms now) in
  let seconds = Int64.max 1L (Int64.div (Int64.add remaining 999L) 1000L) in
  if seconds > 2678400L then Error Error.Invalid_data else Ok (Int64.to_int seconds)

let num = S.int64
let time = Db_time.scalar
let text = S.text ~max_bytes:256 ()
let typ = S.scalar
let pair = S.pair
let param = Q.param
let invalid = Error Error.Invalid_data

module type Tables = sig
  val gate : Q.table
  val gate_id : int64 Q.column
  val gate_key : int64 Q.Key.t
  val gate_value : int64
  val physical : int64 Q.column
  val floor : Db_time.t Q.column
  val generation : int64 Q.column
  val capacity : int64 Q.column
  val width : int64 Q.column
  val global_limit : int64 Q.column
  val peer_limit : int64 Q.column
  val identifier_limit : int64 Q.column
  val buckets : Q.table
  val key : string Q.column
  val by_key : string Q.Key.t
  val attempts : int64 Q.column
  val expires : Db_time.t Q.column
  val valid_value : char -> string -> bool
end

(* Each instance builds its typed queries once. The public root closes both
   instances over migration-owned table descriptors and immutable policies. *)
module Coordinator (T : Tables) = struct
  open T
  type t = {pool : Postgres.pool; policy : policy}

  let valid_policy p =
    let between lo hi v = v >= lo && v <= hi in
    p.generation >= 0L && between 1 4096 p.capacity && p.width_ms >= 1L && p.width_ms <= 2678400000L &&
    List.for_all (between 1 1000000) [p.global_limit; p.peer_limit; p.identifier_limit] &&
    between 1 32 p.sweep_size

  let bucket_state = Q.pair (Q.field attempts) (Q.field expires)
  let bucket_row = Q.pair (Q.field key) bucket_state
  let expiry_order = [Q.asc expires; Q.asc key]
  let due budget = Q.select buckets ~params:(Sql_type.scalar time) bucket_row
      ~where:(Q.at_or_before expires (Q.param time)) ~order_by:expiry_order ~limit:budget

  let gate_projection =
    let fields x y = Q.pair (Q.field x) (Q.field y) in
    Q.pair (fields physical floor)
      (Q.pair (fields generation capacity) (Q.pair (fields width global_limit) (fields peer_limit identifier_limit)))
  let read_gate = Q.find gate ~params:(typ num) gate_projection ~where:(Q.equal gate_id (param num))
  let lock_gate = Q.lock_key gate_key gate_projection

  let check_gate p = function
    | None -> Error Error.Invalid_config
    | Some ((count, floor), ((g, c), ((w, gl), (pl, il)))) ->
        if (g, c, w, gl, pl, il) <> (p.generation, Int64.of_int p.capacity, p.width_ms,
            Int64.of_int p.global_limit, Int64.of_int p.peer_limit, Int64.of_int p.identifier_limit)
        then Error Error.Invalid_config
        else if count < 0L || count > c then invalid
        else Ok (Int64.to_int count, floor)

  let validate t =
    let* row = Postgres.use t.pool (fun s -> Postgres.find_opt s read_gate gate_value) in
    Result.map ignore (check_gate t.policy row)

  let of_pool ~policy pool =
    if not (valid_policy policy) then Error Error.Invalid_config else
    let t = {policy; pool} in
    let* () = validate t in Ok t

  let global_key = "q1/g0:"
  let encode scope value =
    let n = String.length value in
    if n = 0 || n > 256 || not (valid_value scope value) then invalid else
    let name = Printf.sprintf "q1/%c%d:%s" scope n value in
    if String.length name > 256 then invalid else Ok name

  let keys policy peer identifier =
    let add scope limit input entries = match input with
      | None -> Ok entries
      | Some value -> let* encoded = encode scope value in Ok ((encoded, limit) :: entries) in
    let* entries = add 'p' policy.peer_limit peer [global_key, policy.global_limit] in
    let* entries = add 'i' policy.identifier_limit identifier entries in
    (* Disjoint tags and at most one entry per tag guarantee uniqueness. *)
    Ok (List.sort (fun (a, _) (b, _) -> String.compare a b) entries)

  let stored_limit p name =
    if name = global_key then Ok p.global_limit else
    match String.index_opt name ':' with
    | Some split when split >= 5 && split + 1 < String.length name ->
        let tag = name.[3] in
        let* canonical = encode tag (String.sub name (split + 1) (String.length name - split - 1)) in
        if canonical <> name then invalid else
        (match tag with 'p' -> Ok p.peer_limit | 'i' -> Ok p.identifier_limit | _ -> invalid)
    | _ -> invalid

  let earliest = Q.select buckets ~params:S.unit bucket_row ~where:Q.all ~order_by:expiry_order ~limit:1
  let bucket_lock = Q.lock_key by_key bucket_state

  let delete_due =
    let key_param = Q.left (param text) in
    let ending = Q.right (typ text) (Q.left (param time)) in
    let cutoff = Q.right (typ text) (Q.right (typ time) (param time)) in
    Q.delete buckets ~params:(pair (typ text) (pair (typ time) (typ time)))
      ~where:(Q.and_ (Q.equal key key_param)
        (Q.and_ (Q.equal expires ending) (Q.at_or_before expires cutoff)))

  let bucket_params = pair (typ text) (pair (typ num) (typ time))
  let key_param = Q.left (param text)
  let bucket_values = [
    Q.set attempts (Q.right (typ text) (Q.left (param num)));
    Q.set expires (Q.right (typ text) (Q.right (typ num) (param time)))]
  let update_bucket = Q.update buckets ~params:bucket_params bucket_values ~where:(Q.equal key key_param)
  let create_bucket = Q.insert_if_absent buckets ~conflict:by_key ~params:bucket_params
      (Q.set key key_param :: bucket_values) ~returning:(Q.field key)
  let update_gate = Q.update gate ~params:(pair (typ num) (pair (typ time) (typ num)))
      [Q.set physical (Q.left (param num)); Q.set floor (Q.right (typ num) (Q.left (param time)))]
      ~where:(Q.equal gate_id (Q.right (typ num) (Q.right (typ time) (param num))))

  let exactly_one n = if n = 1 then Ok () else invalid

  let validate_row p ~latest ~limit (count, ending) =
    let n = Db_time.to_epoch_ms ending in
    if count < 1L || count > Int64.of_int limit || n = 0L ||
       Int64.rem n p.width_ms <> 0L || Db_time.compare ending latest > 0 then invalid
    else Ok ()

  let cleanup p access count cutoff =
    let* latest = window_end ~width_ms:p.width_ms cutoff in
    let* rows = W.collect access (due p.sweep_size) cutoff in
    let removed = List.length rows in
    if removed > count then invalid else
    let rec delete = function
      | [] -> Ok (count - removed, removed)
      | (name, ((_, ending) as state)) :: rest ->
          let* limit = stored_limit p name in
          let* () = validate_row p ~latest ~limit state in
          let* affected = W.exec access delete_due (name, (ending, cutoff)) in
          let* () = exactly_one affected in delete rest in
    delete rows

  let with_gate t decide =
    Postgres.Unit_of_work.run (Postgres.unit_of_work t.pool) (fun work ->
      W.with_access ~pool:t.pool work (fun a ->
        let* row = W.lock a lock_gate gate_value in
        let* count, floor = check_gate t.policy row in
        let* sample = W.wall_now a in
        let* cutoff = observe ~floor sample in
        let* count, removed = cleanup t.policy a count cutoff in
        let* count, now, decision = decide a ~count ~removed ~cutoff in
        let* affected = W.exec a update_gate (Int64.of_int count, (now, gate_value)) in
        let* () = exactly_one affected in Ok decision))

  let sample_after access floor =
    let* sample = W.wall_now access in observe ~floor sample

  let rec lock_keys access = function
    | [] -> Ok []
    | (name, limit) :: rest ->
        let* state = W.lock access bucket_lock name in
        let* tail = lock_keys access rest in Ok ((name, limit, state) :: tail)

  let later option ending = match option with
    | Some previous when Db_time.compare previous ending >= 0 -> option
    | _ -> Some ending

  (* Construct the complete charge plan before changing any attempts. *)
  let plan p ~latest ~now rows =
    let rec loop fresh blocked writes = function
      | [] -> Ok (fresh, blocked, List.rev writes)
      | (name, _, None) :: tail -> loop (fresh + 1) blocked ((name, true, 1L) :: writes) tail
      | (name, limit, Some ((attempts, ending) as row)) :: tail ->
          let* () = validate_row p ~latest ~limit row in
          if expired ~now ending then loop fresh blocked ((name, false, 1L) :: writes) tail
          else if attempts = Int64.of_int limit then loop fresh (later blocked ending) writes tail
          else loop fresh blocked ((name, false, Int64.succ attempts) :: writes) tail in
    loop 0 None [] rows

  let rec charge a ending = function
    | [] -> Ok ()
    | (name, fresh, count) :: tail ->
        let args = name, (count, ending) in
        let* () = if fresh then
            let* inserted = W.find_opt a create_bucket args in
            if inserted = Some name then Ok () else invalid
          else let* affected = W.exec a update_bucket args in exactly_one affected in
        charge a ending tail

  let capacity_hint p a ~count ~latest now =
    let* rows = W.collect a earliest () in
    match rows with
    | [] when count = 0 -> Ok now
    | [name, ((_, ending) as row)] when count > 0 ->
        let* limit = stored_limit p name in
        let* () = validate_row p ~latest ~limit row in Ok ending
    | _ -> invalid

  let reserve t ~peer ~identifier =
    let p = t.policy in
    let* requested = keys p peer identifier in
    with_gate t (fun a ~count ~removed:_ ~cutoff ->
      let* rows = lock_keys a requested in
      let* now = sample_after a cutoff in
      let* latest = window_end ~width_ms:p.width_ms now in
      let* fresh, blocked, writes = plan p ~latest ~now rows in
      if List.length rows - fresh > count then invalid else
      let* blocked = if count + fresh <= p.capacity then Ok blocked else
          let* hint = capacity_hint p a ~count ~latest now in Ok (later blocked hint) in
      match blocked with
      | Some ending -> let* seconds = retry_seconds ~now ending in Ok (count, now, Exhausted seconds)
      | None -> let* () = charge a latest writes in Ok (count + fresh, now, Admitted))
end

let lowercase_hex = function '0'..'9' | 'a'..'f' -> true | _ -> false

module Account_tables (P : sig
  val tables : Account_model.quota_tables
  val has_identifier : bool
end) = struct
  let { Account_model.gate; gate_id; gate_key; generation; physical; capacity; width_ms = width;
        global_limit; peer_limit; identifier_limit; floor; buckets; key; by_key; attempts; expires } = P.tables
  let gate_value = Account_model.Policy.gate_id
  let valid_value scope value =
    match scope with
    | 'p' -> String.length value = 8 && String.for_all lowercase_hex value
    | 'i' when P.has_identifier ->
        (match Account_model.Email.of_string value with
         | Some email -> Account_model.Email.to_string email = value
         | None -> false)
    | _ -> false
end

module Form = Coordinator (Account_tables (struct
  let tables = Account_model.form_tables
  let has_identifier = false
end))
module Login = Coordinator (Account_tables (struct
  let tables = Account_model.login_tables
  let has_identifier = true
end))

let fixed (p : Account_model.Policy.quota) =
  {generation = p.generation; capacity = p.capacity; width_ms = p.width_ms;
   global_limit = p.global_limit; peer_limit = p.peer_limit;
   identifier_limit = p.identifier_limit; sweep_size = p.sweep_size}

type t = { pool : Postgres.pool; form : Form.t; login : Login.t }
type peer = string

let of_pool pool =
  let* form = Form.of_pool ~policy:(fixed Account_model.Policy.form) pool in
  let* login = Login.of_pool ~policy:(fixed Account_model.Policy.login) pool in
  Ok {pool; form; login}

let validate_pool t pool =
  if t.pool != pool then Error Error.Invalid_config
  else
    let* () = Form.validate t.form in
    Login.validate t.login

let peer_of_ipv4 raw =
  if String.length raw <> 4 then None else
  let hex = "0123456789abcdef" in
  Some (String.init 8 (fun i ->
    let octet = Char.code raw.[i / 2] in
    hex.[if i mod 2 = 0 then octet lsr 4 else octet land 15]))

let reserve_form t ~peer = Form.reserve t.form ~peer:(Some peer) ~identifier:None
let reserve_login t ~peer ~identifier =
  Login.reserve t.login ~peer:(Some peer) ~identifier:(Some (Account_model.Email.to_string identifier))


module Recovery_request = Coordinator (Account_tables (struct
  let tables = Account_model.recovery_request_tables
  let has_identifier = true
end))

module Recovery_redeem = Coordinator (Account_tables (struct
  let tables = Account_model.recovery_redeem_tables
  let has_identifier = false
end))

type recovery = { request : Recovery_request.t; redeem : Recovery_redeem.t }

let recovery_of_pool pool =
  let* request = Recovery_request.of_pool ~policy:(fixed Account_model.Policy.recovery_request) pool in
  let* redeem = Recovery_redeem.of_pool ~policy:(fixed Account_model.Policy.recovery_redeem) pool in
  Ok {request; redeem}

let reserve_recovery_request recovery ~peer ~identifier =
  Recovery_request.reserve recovery.request ~peer:(Some peer)
    ~identifier:(Option.map Account_model.Email.to_string identifier)
let reserve_recovery_redeem recovery ~peer =
  Recovery_redeem.reserve recovery.redeem ~peer:(Some peer) ~identifier:None

module Registration_request = Coordinator (Account_tables (struct
  let tables = Account_model.registration_request_tables
  let has_identifier = true
end))

module Registration_verify = Coordinator (Account_tables (struct
  let tables = Account_model.registration_verify_tables
  let has_identifier = false
end))

type registration = { request : Registration_request.t; verify : Registration_verify.t }

let registration_of_pool pool =
  let* request = Registration_request.of_pool ~policy:(fixed Account_model.Policy.registration_request) pool in
  let* verify = Registration_verify.of_pool ~policy:(fixed Account_model.Policy.registration_verify) pool in
  Ok {request; verify}

let reserve_registration_request registration ~peer ~identifier =
  Registration_request.reserve registration.request ~peer:(Some peer)
    ~identifier:(Option.map Account_model.Email.to_string identifier)
let reserve_registration_verify registration ~peer =
  Registration_verify.reserve registration.verify ~peer:(Some peer) ~identifier:None
