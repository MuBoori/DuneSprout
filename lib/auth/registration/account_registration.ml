open Framework_db
module C = Framework_crypto
module Q = Query
module Pg = Postgres
module W = Pg.Work
module A = Account_model.Account
module Verify = C.Purpose(struct let name = "framework.accounts.email_verification.v1" end)()
module Mail = C.Purpose(struct let name = "framework.accounts.email_verification_mail.v1" end)()
type digest = Verify.t C.Token.digest
type draft = {recipient:Account_model.Email.t; binding:string; sealed:string}
type delivery = {recipient:Account_model.Email.t; binding:string; opened:Db_time.t;
                 sealed:string; attempt:int64}
type poll = Empty | Discarded | Claimed of delivery
let ( let* ) = Result.bind
let email (job:delivery) = job.recipient
let issued_at job = job.opened

let context recipient binding =
  "accounts/verify-mail/v1\000" ^ Account_model.Email.to_string recipient ^ "\000" ^ binding

let prepare ~runtime ~keys ~email:recipient token =
  let* digest = C.Token.digest runtime token in
  let binding = C.Token.digest_to_string digest in
  let* raw = Framework_crypto_bootstrap.Provisioning.token_to_wire runtime token in
  let* envelope = C.Encryption.seal runtime keys ~context:(context recipient binding) raw in
  Ok {recipient;binding;sealed=Base64.encode_exn (C.Encryption.envelope_to_bytes envelope)}

let reveal ~runtime ~keys (job:delivery) =
  let* bytes = Base64.decode job.sealed |> Result.map_error (fun _ -> C.Error.Invalid_input) in
  let* envelope = C.Encryption.envelope_of_bytes Mail.value bytes in
  let* raw = C.Encryption.open_ runtime keys ~context:(context job.recipient job.binding) envelope in
  let* token = C.Token.parse runtime Verify.value raw in
  let* digest = C.Token.digest runtime token in
  if C.Token.digest_to_string digest = job.binding then Ok raw else Error C.Error.Invalid_input

let scalar = Sql_type.scalar
let pair = Sql_type.pair
let number = Sql_type.int64
let address = Account_model.email_text
let encoding = Sql_type.text ~max_bytes:43 ()
let ciphertext = Sql_type.option (Sql_type.text ~max_bytes:512 ())
let time = Db_time.scalar
let ttl = Result.get_ok (Db_time.span_ms 900000L)
let capacity = 256L
let one = function 1 -> Ok () | _ -> Error Error.Invalid_data
let fields id next = Q.pair (Q.field id) next

let gate = Q.table "fw_registration_gate"
let gate_id = Q.column gate "id" number
let physical = Q.column gate "physical" number
let floor = Q.column gate "floor_ms" time
let gate_lock = Q.lock_key (Q.Key.unique gate_id) (fields physical (Q.field floor))
let gate_update = Q.update gate ~params:(pair (scalar number) (pair (scalar number) (scalar time)))
  [Q.set physical (Q.right (scalar number) (Q.left (Q.param number)));
   Q.set floor (Q.right (scalar number) (Q.right (scalar number) (Q.param time)))]
  ~where:(Q.equal gate_id (Q.left (Q.param number)))
let save access size now =
  if size < 0L || size > capacity then Error Error.Invalid_data else
  let* affected = W.exec access gate_update (1L,(size,now)) in
  one affected

let table = Q.table "fw_registration_pending"
let key = Q.column table "email_key" address
let by_key = Q.Key.unique key
let credential = Q.column table "verification_digest" encoding
let opened = Q.column table "issued_ms" time
let expiry = Q.column table "expires_ms" time
let mail = Q.column table "mail_ciphertext" ciphertext
let attempt = Q.column table "mail_attempts" number
let row = fields credential (fields opened (fields expiry (fields mail (Q.field attempt))))
let lock = Q.lock_key by_key row
let key_from_digest = Q.find table ~params:(scalar encoding) (Q.field key)
  ~where:(Q.equal credential (Q.param encoding))
let known = Q.find A.table ~params:(scalar address) (Q.field A.id) ~where:(Q.equal A.email (Q.param address))
let mail_owner = Q.select table ~params:Sql_type.unit (Q.field key)
  ~where:(Q.is_not_null mail) ~order_by:[Q.asc opened;Q.asc key] ~limit:1
let expired = Q.select table ~params:(scalar time) (Q.field key)
  ~where:(Q.at_or_before expiry (Q.param time)) ~order_by:[Q.asc expiry;Q.asc key] ~limit:8
let remove = Q.delete table ~params:(scalar address) ~where:(Q.equal key (Q.param address))

let sweep access now count =
  let* expired = W.collect access expired now in
  let rec remove_expired count = function
    | [] -> Ok count
    | key::rest ->
        let* affected = W.exec access remove key in
        let* () = one affected in
        remove_expired (Int64.pred count) rest in
  let* count = remove_expired count expired in
  if count < 0L then Error Error.Invalid_data else Ok count

let work pool f =
  Pg.Unit_of_work.run (Pg.unit_of_work pool) @@ fun work ->
  W.with_access ~pool work @@ fun access ->
  let* state = W.lock access gate_lock 1L in
  match state with
  | Some (physical,floor) when physical >= 0L && physical <= capacity ->
      let latest = ref floor in
      let sample () =
        let* now = W.wall_now access in
        if Db_time.compare now !latest < 0 then Error Error.Invalid_data
        else (latest := now; Ok now) in
      let* now = sample () in
      let* count = sweep access now physical in
      f access count sample
  | _ -> Error Error.Invalid_config

let insert =
  let mail_state = pair (scalar ciphertext) (scalar number) in
  let dates = pair (scalar time) (pair (scalar time) mail_state) in
  let data = pair (scalar encoding) dates in
  let after_key field = Q.right (scalar address) field in
  let after_digest field = after_key (Q.right (scalar encoding) field) in
  let after_dates field = after_digest (Q.right (scalar time) (Q.right (scalar time) field)) in
  Q.insert table ~params:(pair (scalar address) data) [
    Q.set key (Q.left (Q.param address));
    Q.set credential (after_key (Q.left (Q.param encoding)));
    Q.set opened (after_digest (Q.left (Q.param time)));
    Q.set expiry (after_digest (Q.right (scalar time) (Q.left (Q.param time))));
    Q.set mail (after_dates (Q.left (Q.param ciphertext)));
    Q.set attempt (after_dates (Q.right (scalar ciphertext) (Q.param number)));
  ] ~returning:(Q.field key)

let issue ~pool (draft:draft) =
  work pool @@ fun access count sample ->
  let key = Account_model.Email.to_string draft.recipient in
  let* account = W.find_opt access known key in
  let* existing = W.lock access lock key in
  let* now = sample () in
  if Option.is_some account || (count = capacity && Option.is_none existing) then (
    let* () = save access count now in Ok false)
  else
    let* expiry = Db_time.add now ttl in
    let* count = match existing with
      | None -> Ok (Int64.succ count)
      | Some _ ->
          let* affected = W.exec access remove key in
          let* () = one affected in Ok count in
    let* returned = W.find access insert (key,(draft.binding,(now,(expiry,(Some draft.sealed,0L))))) in
    if returned <> key then Error Error.Invalid_data else
    let* () = save access count now in
    Ok true

let stamp_table = Q.table "fw_verified_emails"
let stamp_account = Q.column stamp_table "account_id" number
let stamp_email = Q.column stamp_table "email_key" address
let stamp_time = Q.column stamp_table "verified_ms" time
let stamp =
  Q.insert stamp_table ~params:(pair (scalar number) (pair (scalar address) (scalar time)))
    [Q.set stamp_account (Q.left (Q.param number));
     Q.set stamp_email (Q.right (scalar number) (Q.left (Q.param address)));
     Q.set stamp_time (Q.right (scalar number) (Q.right (scalar address) (Q.param time)))]
    ~returning:(Q.field stamp_account)

let current opened expiry now =
  Db_time.compare opened now <= 0 && Db_time.compare now expiry < 0 &&
  (match Db_time.add opened ttl with Ok check -> Db_time.compare expiry check = 0 | Error _ -> false)

let redeem ~pool digest ~password =
  let binding = C.Token.digest_to_string digest in
  work pool @@ fun access count sample ->
  let result now = let* () = save access count now in Ok false in
  let* found = W.find_opt access key_from_digest binding in
  match found with
  | None -> let* now = sample () in result now
  | Some key ->
      let* pending = W.lock access lock key in
      let* now = sample () in
      match pending,Account_model.Email.of_string key with
      | Some (stored,(opened,(expiry,_))),Some email
        when stored = binding && key = Account_model.Email.to_string email && current opened expiry now ->
          let* enrolled = Account_credentials.Provisioning.stage access ~email ~password in
          let* confirmed_at = sample () in
          if not (current opened expiry confirmed_at) then Error Error.Conflict else
          let* () = match enrolled with
            | None -> Ok ()
            | Some id when id > 0L ->
                let* stamped = W.find access stamp (id,(key,confirmed_at)) in
                if stamped = id then Ok () else Error Error.Invalid_data
            | Some _ -> Error Error.Invalid_data in
          let* removed = W.exec access remove key in
          let* () = one removed in
          let* () = save access (Int64.pred count) confirmed_at in
          Ok (Option.is_some enrolled)
      | _ -> result now

let update_mail =
  Q.update table ~params:(pair (scalar address) (pair (scalar ciphertext) (scalar number)))
    [Q.set mail (Q.right (scalar address) (Q.left (Q.param ciphertext)));
     Q.set attempt (Q.right (scalar address) (Q.right (scalar ciphertext) (Q.param number)))]
    ~where:(Q.equal key (Q.left (Q.param address)))
let replace access key sealed attempt =
  let* affected = W.exec access update_mail (key,(sealed,attempt)) in
  one affected

let claim ~pool =
  work pool @@ fun access count sample ->
  let* jobs = W.collect access mail_owner () in
  match jobs with
  | [] -> let* now = sample () in let* () = save access count now in Ok Empty
  | [key] ->
      let* pending = W.lock access lock key in
      let* account = W.find_opt access known key in
      let* now = sample () in
      (match pending,Account_model.Email.of_string key with
       | Some (binding,(opened,(expiry,(Some sealed,attempt)))),Some recipient
         when Option.is_none account && key = Account_model.Email.to_string recipient &&
              current opened expiry now && Account_model.valid_digest binding && attempt >= 0L && attempt < 2L ->
           let attempt = Int64.succ attempt in
           let* () = replace access key None attempt in
           let* () = save access count now in
           Ok (Claimed {recipient;binding;opened;sealed;attempt})
       | Some (_,(_,(_,(Some _,_)))),_ ->
           let* affected = W.exec access remove key in
           let* () = one affected in
           let* () = save access (Int64.pred count) now in
           Ok Discarded
       | _ -> Error Error.Invalid_data)
  | _ -> Error Error.Invalid_data

let retry_unsent ~pool job =
  if job.attempt >= 2L then Ok false else
  work pool @@ fun access count sample ->
  let key = Account_model.Email.to_string job.recipient in
  let* pending = W.lock access lock key in
  let* account = W.find_opt access known key in
  let* now = sample () in
  let* () = save access count now in
  match pending with
  | Some (binding,(opened,(expiry,(None,attempt))))
    when Option.is_none account && binding = job.binding && opened = job.opened &&
         attempt = job.attempt && current opened expiry now ->
      let* () = replace access key (Some job.sealed) attempt in Ok true
  | _ -> Ok false
