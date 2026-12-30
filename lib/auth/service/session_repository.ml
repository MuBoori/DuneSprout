open Framework_db
module M = Account_model
module G = M.Session_gate
module S = M.Session
module P = M.Policy
module Q = Query
module W = Postgres.Work
let ( let* ) = Result.bind
let number = Sql_type.int64
let text = Sql_type.text ~max_bytes:43 ()
let time = Db_time.scalar
let typ = Sql_type.scalar
let pair = Sql_type.pair
let fields a b = Q.pair (Q.field a) (Q.field b)
let invalid = Error Error.Invalid_data
let one = function 1 -> Ok () | _ -> invalid

(* The service supplies the exact reservation check. A checkout or statement
   can suspend while an inherited fiber spends it. Check again at the first
   instruction after the call and before submitting any subsequent SQL. *)
let checked check operation =
  check ();
  let result = operation () in
  check ();
  result

type work = {access : W.access; check : unit -> unit}
let statement work operation = checked work.check (fun () -> operation work.access)

type gate = {physical : int64; floor : Db_time.t}
let gate_fields = Q.pair (fields G.version G.capacity) (fields G.physical G.floor)
let gate_read = Q.find G.table ~params:(typ number) gate_fields ~where:(Q.equal G.key (Q.param number))
let gate_lock = Q.lock_key G.by_key gate_fields
let gate = function
  | None -> Error Error.Invalid_config
  | Some ((version, capacity), (physical, floor)) ->
      if version <> P.session_version || capacity <> P.session_capacity then Error Error.Invalid_config
      else if physical < 0L || physical > capacity then invalid
      else Ok {physical; floor}

let validate pool =
  let* row = Postgres.use pool (fun s -> Postgres.find_opt s gate_read P.gate_id) in
  Result.map ignore (gate row)
let lock_gate work =
  let* row = statement work (fun a -> W.lock a gate_lock P.gate_id) in
  gate row

let update_gate =
  let counts = pair (typ number) (typ time) in
  Q.update G.table ~params:(pair counts (typ number))
    [Q.set G.physical (Q.left (Q.left (Q.param number)));
     Q.set G.floor (Q.left (Q.right (typ number) (Q.param time)))]
    ~where:(Q.equal G.key (Q.right counts (Q.param number)))

let save_gate work physical floor =
  if physical < 0L || physical > P.session_capacity then invalid else
  let* n = statement work (fun a -> W.exec a update_gate ((physical, floor), P.gate_id)) in one n

type snapshot = {
  id : int64; digest : string; csrf_digest : string; account_id : int64 option;
  generation : int64; revision : int64; opened : Db_time.t; observed : Db_time.t;
  idle_end : Db_time.t; absolute_end : Db_time.t;
}
let projection = Q.pair (Q.pair (fields S.id S.digest) (fields S.csrf_digest S.account_id))
    (Q.pair (fields S.generation S.revision)
       (Q.pair (fields S.opened S.observed) (fields S.idle_end S.absolute_end)))

let snapshot (((id,digest),(csrf_digest,account_id)),((generation,revision),((opened,observed),(idle_end,absolute_end)))) =
  if id <= 0L || revision < 1L || not (M.valid_digest digest && M.valid_digest csrf_digest &&
     M.valid_session_generation ~account_id ~generation &&
     M.valid_session_times ~opened ~observed ~idle_end ~absolute_end) then invalid
  else
    let idle, absolute = match account_id with
      | None -> P.anonymous_idle, P.anonymous_absolute
      | Some _ -> P.authenticated_idle, P.authenticated_absolute in
    let* max_idle = Db_time.add observed idle in
    let* max_absolute = Db_time.add opened absolute in
    if Db_time.compare absolute_end max_absolute > 0 || Db_time.compare idle_end max_idle > 0
    then invalid else Ok {id; digest; csrf_digest; account_id; generation; revision; opened; observed; idle_end; absolute_end}

let by_digest = Q.find S.table ~params:(typ text) projection ~where:(Q.equal S.digest (Q.param text))
let find ~check pool digest =
  let* candidate = Postgres.use pool (fun session ->
    checked check (fun () -> Postgres.find_opt session by_digest digest)) in
  match candidate with None -> Ok None | Some value -> Result.map Option.some (snapshot value)

let locked = Q.lock_key S.by_id projection
let due = Q.select S.table ~params:(typ time) projection ~where:(Q.at_or_before S.idle_end (Q.param time))
    ~order_by:[Q.asc S.idle_end; Q.asc S.id] ~limit:1
let later a b = if Db_time.compare a b >= 0 then a else b
let sample work floor =
  let* now = statement work W.wall_now in
  if Db_time.compare now floor < 0 then invalid else Ok now
let expired row now =
  Db_time.compare row.idle_end now <= 0 || Db_time.compare row.absolute_end now <= 0

(* Match the locked non-null unique identity and version again in each DML. *)
let identity_type = pair (typ number) (pair (typ text) (typ number))
let identity row = row.id, (row.digest, row.revision)
let identity_predicate id digest revision =
  Q.and_ (Q.equal S.id id) (Q.and_ (Q.equal S.digest digest) (Q.equal S.revision revision))
let id_param = Q.left (Q.param number)
let digest_param = Q.right (typ number) (Q.left (Q.param text))
let revision_param = Q.right (typ number) (Q.right (typ text) (Q.param number))

let delete_due =
  let deadline p = Q.right identity_type p in
  Q.delete S.table ~params:(pair identity_type (pair (typ time) (typ time)))
    ~where:(Q.and_ (identity_predicate (Q.left id_param) (Q.left digest_param) (Q.left revision_param))
      (Q.and_ (Q.equal S.idle_end (deadline (Q.left (Q.param time))))
         (Q.at_or_before S.idle_end (deadline (Q.right (typ time) (Q.param time))))))

let lock_account work row = match row.account_id with
  | None -> Ok true
  | Some id ->
      let* generation = statement work (fun a -> Account_credentials.active_generation a ~id) in
      Ok (generation = Some row.generation)

let authenticated_idle_end row now =
  let* idle = Db_time.add now P.authenticated_idle in
  Ok (if Db_time.compare idle row.absolute_end < 0 then idle else row.absolute_end)

type comparison = Exact | Authenticated_touches

let matches comparison verified current =
  if verified = current then Ok true else
  match comparison with
  | Exact -> Ok false
  | Authenticated_touches ->
      (* These are the only columns that a home touch may update. Compare all
         other persisted fields, including both provider-verified digests. *)
      let prior = {current with revision=verified.revision; observed=verified.observed; idle_end=verified.idle_end} in
      if Option.is_none verified.account_id || prior <> verified || current.revision <= verified.revision ||
         Db_time.compare current.observed verified.observed <= 0 ||
         Db_time.compare current.idle_end verified.idle_end < 0 then Ok false
      else
        let* expected = authenticated_idle_end current current.observed in
        Ok (Db_time.compare current.idle_end expected = 0)

let lock_snapshot work comparison verified =
  let* value = statement work (fun a -> W.lock a locked verified.id) in
  match value with
  | None -> Ok None
  | Some value ->
      let* current = snapshot value in
      let* accepted = matches comparison verified current in
      Ok (if accepted then Some current else None)

let sweep work =
  let* g = lock_gate work in
  let* cutoff = sample work g.floor in
  let* rows = statement work (fun a -> W.collect a due cutoff) in
  match rows with
  | [] -> save_gate work g.physical cutoff
  | [value] when g.physical > 0L ->
      let* row = snapshot value in
      let* _active = lock_account work row in
      let* current = lock_snapshot work Exact row in
      let* now = sample work (later row.observed cutoff) in
      if not (Option.is_some current && expired row now) then invalid else
      let* n = statement work (fun a -> W.exec a delete_due (identity row, (row.idle_end, now))) in
      let* () = one n in save_gate work (Int64.pred g.physical) now
  | _ -> invalid

let insert_session =
  let account = Sql_type.option number in
  let digests = pair (typ text) (typ text) in
  let counters = pair (typ number) (typ number) in
  let state = pair (typ account) counters in
  let deadlines = pair (typ time) (typ time) in
  let times = pair (typ time) deadlines in
  let after_digests p = Q.right digests p in
  let after_state p = after_digests (Q.right state p) in
  let counter p = after_digests (Q.left (Q.right (typ account) p)) in
  let start = after_state (Q.left (Q.param time)) in
  Q.insert S.table ~params:(pair digests (pair state times)) [
    Q.set S.digest (Q.left (Q.left (Q.param text)));
    Q.set S.csrf_digest (Q.left (Q.right (typ text) (Q.param text)));
    Q.set S.account_id (after_digests (Q.left (Q.left (Q.param account))));
    Q.set S.generation (counter (Q.left (Q.param number)));
    Q.set S.revision (counter (Q.right (typ number) (Q.param number)));
    Q.set S.opened start; Q.set S.observed start;
    Q.set S.idle_end (after_state (Q.right (typ time) (Q.left (Q.param time))));
    Q.set S.absolute_end (after_state (Q.right (typ time) (Q.right (typ time) (Q.param time))));
  ] ~returning:projection

let insert_fresh work ~account_id ~generation ~opened ~digest ~csrf_digest =
  let idle, absolute = match account_id with
    | None -> P.anonymous_idle, P.anonymous_absolute
    | Some _ -> P.authenticated_idle, P.authenticated_absolute in
  let* idle_end = Db_time.add opened idle in
  let* absolute_end = Db_time.add opened absolute in
  let* inserted = statement work (fun a -> W.find a insert_session
    ((digest, csrf_digest), ((account_id, (generation, 1L)), (opened, (idle_end, absolute_end))))) in
  let* row = snapshot inserted in
  if row = {id=row.id; digest; csrf_digest; account_id; generation; revision=1L;
            opened; observed=opened; idle_end; absolute_end} then Ok row else Error Error.Rollback_only

let absent work digest =
  let* existing = statement work (fun a -> W.find_opt a by_digest digest) in
  if Option.is_some existing then Error Error.Conflict else Ok ()

let allocate work ~digest ~csrf_digest =
  let* g = lock_gate work in
  if g.physical >= P.session_capacity then Error Error.Busy else
  let* () = absent work digest in
  let* opened = sample work g.floor in
  let* row = insert_fresh work ~account_id:None ~generation:0L ~opened ~digest ~csrf_digest in
  let* now = statement work W.wall_now in
  if Db_time.compare now opened < 0 || expired row now then Error Error.Rollback_only else
  let* physical = M.successor g.physical in
  let* () = save_gate work physical now in Ok row

let touch =
  let values = pair (typ number) (pair (typ time) (typ time)) in
  let after_id p = Q.right identity_type p in
  let times p = after_id (Q.right (typ number) p) in
  Q.update S.table ~params:(pair identity_type values) [
    Q.set S.revision (after_id (Q.left (Q.param number)));
    Q.set S.observed (times (Q.left (Q.param time)));
    Q.set S.idle_end (times (Q.right (typ time) (Q.param time)));
  ] ~where:(identity_predicate (Q.left id_param) (Q.left digest_param) (Q.left revision_param))

let next_touch row now =
  if Db_time.compare now row.observed = 0 then Ok None else
  let* revision = M.successor row.revision in
  let* idle_end = authenticated_idle_end row now in
  Ok (Some (revision, idle_end))

let live_at verified current now = not (expired verified now || expired current now)

let locked_live work g comparison verified =
  let* current = lock_snapshot work comparison verified in
  match current with
  | None -> Ok None
  | Some _ when g.physical = 0L -> invalid
  | Some current ->
      let* now = sample work (later g.floor current.observed) in
      if live_at verified current now then Ok (Some (current, now)) else
      let* () = save_gate work g.physical now in Ok None

module Flash = struct
  type notice = Signed_in
  let table = Q.table "fw_session_flash"
  let key = Q.column table "session_id" number
  let code = Q.column table "notice" number
  let expires = Q.column table "expires_ms" time
  let lifetime = Result.get_ok (Db_time.span_ms 30_000L)
  let stored_code = function Signed_in -> 1L

  let deadline row =
    let earlier left right = if Db_time.compare left right <= 0 then left else right in
    Result.map (fun end_at -> earlier end_at (earlier row.idle_end row.absolute_end))
      (Db_time.add row.opened lifetime)

  let insert = Q.insert table ~params:(pair (typ number) (pair (typ number) (typ time))) [
    Q.set key (Q.left (Q.param number));
    Q.set code (Q.right (typ number) (Q.left (Q.param number)));
    Q.set expires (Q.right (typ number) (Q.right (typ number) (Q.param time)));
  ] ~returning:(Q.pair (Q.field key) (fields code expires))

  let read = Q.find table ~params:(typ number) (fields code expires)
    ~where:(Q.equal key (Q.param number))

  let delete =
    let rest parameter = Q.right (typ number) parameter in
    let where = Q.and_ (Q.equal key (Q.left (Q.param number)))
      (Q.and_ (Q.equal code (rest (Q.left (Q.param number))))
        (Q.equal expires (rest (Q.right (typ number) (Q.param time))))) in
    Q.delete table ~params:(pair (typ number) (pair (typ number) (typ time))) ~where

  let store work row = function
    | None -> Ok ()
    | Some notice ->
        let* expires = deadline row in
        let expected = row.id, (stored_code notice, expires) in
        let* observed = statement work (fun access -> W.find access insert expected) in
        if observed = expected then Ok () else Error Error.Rollback_only

  (* Session authorization already holds the shared gate and exact session
     lock. Match the observed immutable row in the delete as a final check. *)
  let take work row now =
    let* pending = statement work (fun access -> W.find_opt access read row.id) in
    let* expires = match pending with
      | None -> Ok None
      | Some (code,expires) ->
          let* maximum = deadline row in
          if code <> stored_code Signed_in || Db_time.compare expires maximum > 0 then invalid else
          let* removed = statement work (fun access -> W.exec access delete (row.id, (code,expires))) in
          let* () = one removed in
          Ok (Some expires) in
    let* observed = sample work now in
    let notice = match expires with
      | Some expires when Db_time.compare observed expires < 0 -> Some Signed_in
      | None | Some _ -> None in
    Ok (notice, observed)
end

type read = Login_form | Home | Home_flash
type authorization = Denied | Anonymous_form | Authenticated_redirect
  | Logout_form of snapshot * Flash.notice option

let authorize work use verified =
  let* g = lock_gate work in
  let* active = lock_account work verified in
  let comparison = match use with Login_form -> Exact | Home | Home_flash -> Authenticated_touches in
  let* valid = locked_live work g comparison verified in
  match valid with
  | None -> Ok Denied
  | Some (current, now) ->
      let* outcome, now =
        if not active then Ok (Denied,now) else
        match use, current.account_id with
        | Login_form, None -> Ok (Anonymous_form,now)
        | Login_form, Some _ -> Ok (Authenticated_redirect,now)
        | (Home | Home_flash), None -> Ok (Denied,now)
        | (Home | Home_flash), Some _ ->
            let* flash, observed = if use = Home_flash then Flash.take work current now else Ok (None,now) in
            if not (live_at verified current observed) then Ok (Denied,observed) else
            let* change = next_touch current observed in
            let* () = match change with
              | None -> Ok ()
              | Some (revision, idle_end) ->
                  let* n = statement work (fun a -> W.exec a touch (identity current, (revision, (observed, idle_end)))) in
                  one n in
            Ok (Logout_form (current,flash),observed) in
      let* () = save_gate work g.physical now in Ok outcome

let delete_exact = Q.delete S.table ~params:identity_type
    ~where:(identity_predicate id_param digest_param revision_param)

let remove work row =
  let* count = statement work (fun a -> W.exec a delete_exact (identity row)) in one count

let rotate work account predecessor ~upgrade ~digest ~csrf_digest ~flash =
  let* g = lock_gate work in
  let* exact = statement work (fun a -> Account_credentials.matches_locked a account) in
  if not exact || Option.is_some predecessor.account_id then Ok None else
  let id = Account_credentials.id account in
  let* generation = statement work (fun a -> Account_credentials.active_generation a ~id) in
  match generation with
  | None -> Ok None
  | Some generation ->
      let* valid = locked_live work g Exact predecessor in
      match valid with
      | None -> Ok None
      | Some (_, opened) ->
          if digest = predecessor.digest || csrf_digest = predecessor.csrf_digest then Error Error.Conflict else
          let* () = absent work digest in
          let* () = match upgrade with
            | None -> Ok ()
            | Some replacement -> statement work (fun a -> Account_credentials.Rehash.stage a account replacement) in
          let* successor = insert_fresh work ~account_id:(Some id) ~generation ~opened ~digest ~csrf_digest in
          let* () = Flash.store work successor flash in
          let* final = sample work opened in
          if expired predecessor final || expired successor final then Error Error.Rollback_only else
          let* () = remove work predecessor in
          let* () = save_gate work g.physical final in Ok (Some successor)

let revoke work verified =
  let* g = lock_gate work in
  let* active = lock_account work verified in
  if not active || Option.is_none verified.account_id then Ok None else
  let* valid = locked_live work g Authenticated_touches verified in
  match valid with
  | None -> Ok None
  | Some (current, now) ->
      let* () = remove work current in
      let* () = save_gate work (Int64.pred g.physical) now in Ok (Some current)

(* An already authenticated recipient grant uses the stable account identity
   and generation. This projection cannot read an email or verifier using
   the recipient role. Its update privilege targets only the lock column. *)
let recipient_account = Q.lock_key M.Account.by_id
  (Q.pair (Q.field M.Account.active) (fields M.Account.generation M.Account.credential_revision))
let recipient_floor = Q.update G.table ~params:(pair (typ time) (typ number))
  [Q.set G.floor (Q.left (Q.param time))] ~where:(Q.equal G.key (Q.right (typ time) (Q.param number)))

let recipient_evidence work verified = match verified.account_id with
  | None -> Error Error.Not_found
  | Some id ->
      let* g = lock_gate work in
      let* account = statement work (fun a -> W.lock a recipient_account id) in
      match account with
      | Some (true,(generation,revision)) when generation = verified.generation && revision > 0L ->
          let* current = lock_snapshot work Authenticated_touches verified in
          (match current with
           | Some current when g.physical > 0L ->
               let* now = sample work (later g.floor current.observed) in
               if not (live_at verified current now) then Error Error.Not_found else
               let* n = statement work (fun a -> W.exec a recipient_floor (now,P.gate_id)) in
               let* () = one n in Ok (current,id,generation,revision,now)
           | Some _ -> invalid
           | None -> Error Error.Not_found)
      | _ -> Error Error.Not_found


let recipient work verified =
  Result.map (fun (_,id,generation,revision,_) -> id,generation,revision)
    (recipient_evidence work verified)

module Recent = struct
  let receipts = Q.table "fw_recent_password"
  let session = Q.column receipts "session_id" number
  let purpose_type = Sql_type.text ~max_bytes:63 ()
  let purpose = Q.column receipts "purpose" purpose_type
  let generation = Q.column receipts "generation" number
  let revision = Q.column receipts "credential_revision" number
  let confirmed = Q.column receipts "confirmed_ms" time
  let expires = Q.column receipts "expires_ms" time
  let lifespan = Result.get_ok (Db_time.span_ms 300_000L)

  let find = Q.find receipts ~params:(typ number)
    (Q.pair (Q.field purpose) (Q.pair (fields generation revision) (fields confirmed expires)))
    ~where:(Q.equal session (Q.param number))

  let validate pool =
    Postgres.use pool (fun session ->
      let* allowed = Postgres.Recent_password_adapter.can_attest session in
      if not allowed then Error Error.Invalid_config else
      let* impossible = Postgres.find_opt session find 0L in
      if Option.is_none impossible then Ok () else Error Error.Invalid_config)

  let save =
    let open Q in
    let pair = Sql_type.pair in
    let purpose_tail = pair (typ purpose_type) (pair (typ number) (pair (typ number) (pair (typ time) (typ time)))) in
    let identity p = Q.right (typ number) p in
    let after_purpose p = identity (Q.right (typ purpose_type) p) in
    let after_generation p = after_purpose (Q.right (typ number) p) in
    let clock p = after_generation (Q.right (typ number) p) in
    Q.upsert_batch receipts ~params:(pair (typ number) purpose_tail)
      ~conflict:[Upsert.Field session]
      ~update:[Upsert.Field purpose; Upsert.Field generation; Upsert.Field revision;
               Upsert.Field confirmed; Upsert.Field expires]
      [set session (left (param number)); set purpose (identity (left (param purpose_type)));
       set generation (after_purpose (left (param number)));
       set revision (after_generation (left (param number)));
       set confirmed (clock (left (param time))); set expires (clock (right (typ time) (param time)))]

  let confirm work verified account purpose =
    let* current,id,generation,revision,now = recipient_evidence work verified in
    if id <> Account_credentials.id account then Error Error.Not_found else
    let* exact = statement work (fun access -> Account_credentials.matches_locked access account) in
    if not exact then Error Error.Not_found else
    let* expiry = Db_time.add now lifespan in
    let* changed = statement work (fun access ->
      W.upsert_batch access save [current.id,(purpose,(generation,(revision,(now,expiry))))]) in
    one changed

  let email = Q.lock_key M.Account.by_id (Q.field M.Account.email)
  let sign_in_email work id =
    let* value = statement work (fun access -> W.lock access email id) in
    Option.to_result ~none:Error.Not_found value

  let authorize work verified purpose =
    let* current,id,generation,revision,now = recipient_evidence work verified in
    let* receipt = statement work (fun access -> W.find_opt access find current.id) in
    match receipt with
    | Some (expected, ((prior_generation,prior_revision),(issued,expiry)))
      when expected = purpose && prior_generation = generation && prior_revision = revision
           && Db_time.compare issued now <= 0 && Db_time.compare now expiry < 0 ->
        let* expected_expiry = Db_time.add issued lifespan in
        if Db_time.compare expected_expiry expiry = 0 then Ok (current,id,generation,revision)
        else Error Error.Invalid_data
    | _ -> Error Error.Not_found
end
