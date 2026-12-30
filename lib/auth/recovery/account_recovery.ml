open Framework_db
module C = Framework_crypto
module Q = Query
module Pg = Postgres
module W = Pg.Work
module A = Account_model.Account
module Reset = C.Purpose(struct let name = "framework.accounts.password_reset.v1" end)()
type digest = Reset.t C.Token.digest

let ( let* ) = Result.bind
let scalar = Sql_type.scalar
let pair = Sql_type.pair
let number = Sql_type.int64
let text = Sql_type.text ~max_bytes:43 ()
let time = Db_time.scalar
let email_text = Account_model.email_text
let verifier = Account_model.verifier_text
let ttl = Result.get_ok (Db_time.span_ms 900000L)
let one = function 1 -> Ok () | _ -> Error Error.Invalid_data
let canonical_email key = match Account_model.Email.of_string key with
  | Some email -> Account_model.Email.to_string email = key
  | None -> false

let gate = Q.table "fw_recovery_gate"
let gate_id = Q.column gate "id" number
let floor = Q.column gate "floor_ms" time
let lock_gate = Q.lock_key (Q.Key.unique gate_id) (Q.field floor)
let save_floor = Q.update gate ~params:(pair (scalar number) (scalar time))
  [Q.set floor (Q.right (scalar number) (Q.param time))]
  ~where:(Q.equal gate_id (Q.left (Q.param number)))

let with_gate access f =
  let* floor = W.lock access lock_gate 1L in
  match floor with
  | None -> Error Error.Invalid_config
  | Some floor ->
      let now () =
        let* sampled = W.wall_now access in
        if Db_time.compare sampled floor < 0 then Error Error.Invalid_data else
        let* affected = W.exec access save_floor (1L,sampled) in
        let* () = one affected in
        Ok sampled in
      f now

let slots = Q.table "fw_recovery_tokens"
let account_id = Q.column slots "account_id" number
let by_account = Q.Key.unique account_id
let reset_digest = Q.column slots "reset_digest" text
let generation = Q.column slots "generation" number
let credential_revision = Q.column slots "credential_revision" number
let issued = Q.column slots "issued_ms" time
let expiry = Q.column slots "expires_ms" time
let fields column next = Q.pair (Q.field column) next

let slot = fields reset_digest (fields generation (fields credential_revision (fields issued (Q.field expiry))))
let read_slot = Q.lock_key by_account slot
let by_digest = Q.find slots ~params:(scalar text) (Q.field account_id)
  ~where:(Q.equal reset_digest (Q.param text))
let remove = Q.delete slots ~params:(scalar number) ~where:(Q.equal account_id (Q.param number))

let insert =
  let tail = pair (scalar time) (scalar time) in
  let versions = pair (scalar number) (pair (scalar number) tail) in
  let value = pair (scalar text) versions in
  let rest field = Q.right (scalar number) field in
  let version field = rest (Q.right (scalar text) field) in
  let timestamp field = version (Q.right (scalar number) (Q.right (scalar number) field)) in
  Q.insert slots ~params:(pair (scalar number) value) [
    Q.set account_id (Q.left (Q.param number));
    Q.set reset_digest (rest (Q.left (Q.param text)));
    Q.set generation (version (Q.left (Q.param number)));
    Q.set credential_revision (version (Q.right (scalar number) (Q.left (Q.param number))));
    Q.set issued (timestamp (Q.left (Q.param time)));
    Q.set expiry (timestamp (Q.right (scalar time) (Q.param time)));
  ] ~returning:(Q.field account_id)

let known_owner = Q.find A.table ~params:(scalar email_text) (Q.field A.id)
  ~where:(Q.equal A.email (Q.param email_text))
let lock_owner = Q.lock_key A.by_id
  (fields A.email (fields A.active (fields A.generation (Q.field A.credential_revision))))

let update_verifier = Q.update_batch A.by_id
  ~params:(pair (scalar verifier) (pair (scalar number) (scalar number)))
  [Q.set A.verifier (Q.left (Q.param verifier));
   Q.set A.generation (Q.right (scalar verifier) (Q.left (Q.param number)));
   Q.set A.credential_revision (Q.right (scalar verifier) (Q.right (scalar number) (Q.param number)))]

let no_change now = Result.map (fun _ -> false) (now ())

let issue ~pool ~work ~email digest =
  let email = Account_model.Email.to_string email in
  let digest = C.Token.digest_to_string digest in
  W.with_access ~pool work @@ fun access ->
  with_gate access @@ fun now ->
  let* found = W.find_opt access known_owner email in
  match found with
  | Some owner when owner > 0L ->
      let* version = W.lock access lock_owner owner in
      (match version with
       | Some (key,(true,(v,rev))) when key = email && v > 0L && rev > 0L ->
           let* existing = W.lock access read_slot owner in
           let* opened = now () in
           let* deadline = Db_time.add opened ttl in
           let* affected = W.exec access remove owner in
           if affected <> (if Option.is_some existing then 1 else 0) then Error Error.Invalid_data else
           let* inserted = W.find access insert (owner,(digest,(v,(rev,(opened,deadline))))) in
           if inserted = owner then Ok true else Error Error.Invalid_data
       | _ -> no_change now)
  | _ -> no_change now

let redeem ~pool digest ~replacement =
  let digest = C.Token.digest_to_string digest in
  let verifier = Framework_crypto_persistence.Password.record_to_string replacement in
  Pg.Unit_of_work.run (Pg.unit_of_work pool) @@ fun work ->
  W.with_access ~pool work @@ fun access ->
  with_gate access @@ fun now ->
  let* found = W.find_opt access by_digest digest in
  match found with
  | Some owner when owner > 0L ->
      let* account = W.lock access lock_owner owner in
      let* token = W.lock access read_slot owner in
      let* now = now () in
      (match account,token with
       | Some (key,(true,(v,rev))),Some (stored,(bound_v,(bound_rev,(opened,expires))))
         when canonical_email key && v > 0L && rev > 0L && v = bound_v && rev = bound_rev &&
              stored = digest && Db_time.compare opened now <= 0 && Db_time.compare now expires < 0 ->
           let* expected_expiry = Db_time.add opened ttl in
           if Db_time.compare expires expected_expiry <> 0 then Error Error.Invalid_data else
           let* next_v = Account_model.successor v in
           let* next_rev = Account_model.successor rev in
           let* removed = W.exec access remove owner in
           let* () = one removed in
           let* changed = W.update_batch access update_verifier [owner] (verifier,(next_v,next_rev)) in
           let* () = one changed in
           Ok true
       | _ -> Ok false)
  | _ -> no_change now

module Outbox = struct
  module Purpose = C.Purpose(struct let name = "framework.accounts.password_reset_delivery.v1" end)()
  module Encryption = C.Encryption
  type draft = {recipient:Account_model.Email.t; digest:digest; ciphertext:string}
  type delivery = {owner:int64; recipient:Account_model.Email.t; binding:string;
                   opened:Db_time.t; attempt:int64; ciphertext:string}
  type poll = Empty | Skipped | Claimed of delivery

  let email delivery = delivery.recipient
  let issued_at delivery = delivery.opened
  let context recipient digest =
    "accounts/reset-mail/v1\000" ^ Account_model.Email.to_string recipient ^ "\000" ^ digest

  let prepare ~runtime ~keys ~email:recipient token =
    let* digest = C.Token.digest runtime token in
    let* raw = Framework_crypto_bootstrap.Provisioning.token_to_wire runtime token in
    let* message = Encryption.seal runtime keys ~context:(context recipient (C.Token.digest_to_string digest)) raw in
    let ciphertext = Encryption.envelope_to_bytes message |> Base64.encode_exn in
    Ok {recipient; digest; ciphertext}

  let reveal ~runtime ~keys delivery =
    let* bytes = Base64.decode delivery.ciphertext |> Result.map_error (fun _ -> C.Error.Invalid_input) in
    let* envelope = Encryption.envelope_of_bytes Purpose.value bytes in
    let* raw = Encryption.open_ runtime keys ~context:(context delivery.recipient delivery.binding) envelope in
    let* token = C.Token.parse runtime Reset.value raw in
    let* digest = C.Token.digest runtime token in
    if C.Token.digest_to_string digest = delivery.binding then Ok raw else Error C.Error.Invalid_input

  let ciphertext = Sql_type.option (Sql_type.text ~max_bytes:512 ())
  let mail = Q.column slots "mail_ciphertext" ciphertext
  let attempts = Q.column slots "mail_attempts" number
  let update_mail =
    let encoding = pair (scalar ciphertext) (scalar number) in
    Q.update slots ~params:(pair (scalar text) encoding)
      [Q.set mail (Q.right (scalar text) (Q.left (Q.param ciphertext)));
       Q.set attempts (Q.right (scalar text) (Q.right (scalar ciphertext) (Q.param number)))]
      ~where:(Q.equal reset_digest (Q.left (Q.param text)))
  let replace access binding bytes attempt =
    let* affected = W.exec access update_mail (binding,(bytes,attempt)) in
    one affected

  let stage ~pool ~work (draft:draft) =
    let* issued = issue ~pool ~work ~email:draft.recipient draft.digest in
    if not issued then Ok false else
    W.with_access ~pool work @@ fun access ->
    let* () = replace access (C.Token.digest_to_string draft.digest) (Some draft.ciphertext) 0L in
    Ok true

  let pending = Q.select slots ~params:Sql_type.unit (Q.field account_id)
    ~where:(Q.is_not_null mail) ~order_by:[Q.asc account_id] ~limit:1
  let mail_slot = Q.lock_key by_account (Q.pair slot (fields mail (Q.field attempts)))

  let with_current pool f =
    Pg.Unit_of_work.run (Pg.unit_of_work pool) @@ fun work ->
    W.with_access ~pool work @@ fun access -> with_gate access (f access)

  let checked access now owner =
    let* account = W.lock access lock_owner owner in
    let* state = W.lock access mail_slot owner in
    let* now = now () in
    match account,state with
    | Some (key,(true,(v,rev))),Some ((binding,(bound_v,(bound_rev,(opened,expires)))),(mail,attempt))
      when canonical_email key && v > 0L && rev > 0L && v = bound_v && rev = bound_rev &&
           Account_model.valid_digest binding && Db_time.compare opened now <= 0 &&
           Db_time.compare now expires < 0 && attempt >= 0L && attempt <= 2L ->
        let* expected_expiry = Db_time.add opened ttl in
        if Db_time.compare expires expected_expiry <> 0 then Error Error.Invalid_data
        else Ok (Some (key,binding,opened,mail,attempt),state)
    | _ -> Ok (None,state)

  let claim ~pool =
    with_current pool @@ fun access now ->
    let* ready = W.collect access pending () in
    match ready with
    | [] -> let* _ = now () in Ok Empty
    | [owner] when owner > 0L ->
        let* current,state = checked access now owner in
        (match current,state with
         | Some (key,binding,opened,Some ciphertext,attempt),_ when attempt < 2L ->
             let recipient = Option.get (Account_model.Email.of_string key) in
             let attempt = Int64.succ attempt in
             let* () = replace access binding None attempt in
             Ok (Claimed {owner;recipient;binding;opened;attempt;ciphertext})
         | _,Some ((binding,_),(Some _,attempt)) ->
             let* () = replace access binding None attempt in
             Ok Skipped
         | _ -> Error Error.Invalid_data)
    | _ -> Error Error.Invalid_data

  let retry_unsent ~pool (delivery:delivery) =
    if delivery.attempt >= 2L then Ok false else
    with_current pool @@ fun access now ->
    let* current,_ = checked access now delivery.owner in
    match current with
    | Some (email,binding,opened,None,attempt)
      when email = Account_model.Email.to_string delivery.recipient &&
           binding = delivery.binding && opened = delivery.opened && attempt = delivery.attempt ->
        let* () = replace access binding (Some delivery.ciphertext) attempt in
        Ok true
    | _ -> Ok false
end
