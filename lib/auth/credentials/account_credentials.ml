open Framework_db
module Q = Query
module A = Account_model.Account
module Codec = Framework_crypto_persistence.Password

type evidence = {
  id : int64;
  email_key : string;
  verifier : string;
  active : bool;
  generation : int64;
  credential_revision : int64;
  lock_slot : int64;
}

type snapshot = {
  evidence : evidence;
  eligible : Framework_crypto.Password.record option;
}

let ( let* ) = Result.bind

let row =
  let open Q in
  let revision_and_slot = pair (field A.credential_revision) (field A.lock_slot) in
  let state = pair (field A.active) (pair (field A.generation) revision_and_slot) in
  pair (field A.id) (pair (field A.email) (pair (field A.verifier) state))

let evidence (id, (email_key, (verifier, (active, (generation, (credential_revision, lock_slot)))))) =
  {id; email_key; verifier; active; generation; credential_revision; lock_slot}

let by_email =
  let text = Account_model.email_text in
  Q.find A.table ~params:(Sql_type.scalar text) row
    ~where:(Q.equal A.email (Q.param text))

type candidate = {requested_key : string; stored : evidence}

let decode ~mixed_profiles {requested_key=email_key; stored=evidence} =
  let eligible =
    if evidence.id > 0L && evidence.email_key = email_key && evidence.active &&
       evidence.generation > 0L && evidence.credential_revision > 0L
    then match Codec.record_of_string evidence.verifier with
      | Ok record -> Some record
      | Error _ when mixed_profiles ->
          Result.to_option (Framework_crypto_internal.Password.Candidate.record_of_string evidence.verifier)
      | Error _ -> None
    else None
  in
  {evidence; eligible}

let decode_candidate = decode ~mixed_profiles:false
let decode_mixed_candidate = decode ~mixed_profiles:true

let read_candidate session email =
  let requested_key = Account_model.Email.to_string email in
  let* row = Postgres.find_opt session by_email requested_key in
  Ok (Option.map (fun row -> {requested_key; stored=evidence row}) row)

let by_id =
  Q.find A.table ~params:(Sql_type.scalar Sql_type.int64) row
    ~where:(Q.equal A.id (Q.param Sql_type.int64))

let read_candidate_id session id =
  let* row = Postgres.find_opt session by_id id in
  let candidate row =
    let stored = evidence row in
    match Account_model.Email.of_string stored.email_key with
    | Some email when Account_model.Email.to_string email = stored.email_key ->
        Some ({requested_key=stored.email_key; stored}, email)
    | _ -> None in
  Ok (Option.bind row candidate)

let find pool email =
  let* row = Postgres.use pool (fun session -> read_candidate session email) in
  Ok (Option.map decode_candidate row)

type version = Version of int64 * int64 * int64
let version {evidence; _} = Version (evidence.id, evidence.generation, evidence.credential_revision)

let id snapshot = snapshot.evidence.id
let eligible_record snapshot = snapshot.eligible

let locked_evidence = Q.lock_key A.by_id row

let same_evidence left right =
  left.id = right.id && left.email_key = right.email_key &&
  left.verifier = right.verifier && left.active = right.active &&
  left.generation = right.generation && left.credential_revision = right.credential_revision &&
  left.lock_slot = right.lock_slot

let matches_locked access snapshot =
  let* current = Postgres.Work.lock access locked_evidence (id snapshot) in
  match current with
  | Some row -> Ok (same_evidence (evidence row) snapshot.evidence)
  | None -> Ok false

let locked_generation =
  Q.(lock_key A.by_id
       (pair (field A.email) (pair (field A.active) (pair (field A.generation) (field A.credential_revision)))))

let active_generation access ~id =
  if id <= 0L then Ok None
  else
    let* state = Postgres.Work.lock access locked_generation id in
    match state with
    | Some (email, (true, (generation, credential_revision)))
      when generation > 0L && credential_revision > 0L ->
        (match Account_model.Email.of_string email with
         | Some canonical when Account_model.Email.to_string canonical = email -> Ok (Some generation)
         | _ -> Ok None)
    | _ -> Ok None

module Provisioning = struct
  let insert_query =
    let email = Account_model.email_text and verifier = Account_model.verifier_text in
    let open Sql_type in
    let tail = pair (scalar int64) (pair (scalar int64) (scalar int64)) in
    let state = pair (scalar bool) tail in
    let credential = pair (scalar verifier) state in
    let after_email p = Q.right (scalar email) p in
    let security p = after_email (Q.right (scalar verifier) p) in
    let counters p = security (Q.right (scalar bool) p) in
    Q.insert_if_absent A.table ~conflict:A.by_email ~params:(pair (scalar email) credential) [
      Q.set A.email (Q.left (Q.param email));
      Q.set A.verifier (after_email (Q.left (Q.param verifier)));
      Q.set A.active (security (Q.left (Q.param bool)));
      Q.set A.generation (counters (Q.left (Q.param int64)));
      Q.set A.credential_revision (counters (Q.right (scalar int64) (Q.left (Q.param int64))));
      Q.set A.lock_slot (counters (Q.right (scalar int64) (Q.right (scalar int64) (Q.param int64))));
    ] ~returning:(Q.field A.id)

  let stage access ~email ~password =
    let email = Account_model.Email.to_string email in
    let verifier = Codec.record_to_string password in
    Postgres.Work.find_opt access insert_query (email,(verifier,(true,(1L,(1L,0L)))))

  let insert pool ~email ~password =
    let email = Account_model.Email.to_string email in
    let verifier = Codec.record_to_string password in
    Postgres.use pool (fun session ->
      Postgres.transaction session (fun () ->
        let* id = Postgres.find_opt session insert_query (email, (verifier, (true, (1L, (1L, 0L))))) in
        match id with
        | Some id when id > 0L -> Ok id
        | Some _ -> Error Error.Invalid_data
        | None -> Error Error.Conflict))
end

module Rehash = struct
  let can_advance {evidence; _} = evidence.credential_revision < Int64.max_int

  let view = Q.table "fw_account_rehash_v2"
  let number = Sql_type.int64 and email_type = Account_model.email_text
  let verifier = Account_model.verifier_text
  let id = Q.column view "id" number
  let email = Q.column view "email_key" email_type
  let current = Q.column view "verifier" verifier
  let active = Q.column view "active" Sql_type.bool
  let generation = Q.column view "generation" number
  let revision = Q.column view "credential_revision" number
  let slot = Q.column view "lock_slot" number
  let replacement = Q.column view "replacement" verifier

  let update =
    let open Q in
    let open Sql_type in
    let counters = pair (scalar int64) (pair (scalar int64) (scalar int64)) in
    let state = scalar bool in
    let security = pair state counters in
    let identity = pair (scalar int64) (pair (scalar email_type) (scalar verifier)) in
    let evidence = pair identity security in
    let evidence_parameter p = right (scalar verifier) p in
    let identity_parameter p = evidence_parameter (left p) in
    let state_parameter p = evidence_parameter (right identity p) in
    let counter_parameter p = state_parameter (right state p) in
    let expected =
      and_ (equal id (identity_parameter (left (param int64))))
        (and_ (equal email (identity_parameter (right (scalar int64) (left (param email_type)))))
          (and_ (equal current (identity_parameter (right (scalar int64) (right (scalar email_type) (param verifier)))))
            (and_ (equal active (state_parameter (left (param bool))))
              (and_ (equal generation (counter_parameter (left (param int64))))
                (and_ (equal revision (counter_parameter (right (scalar int64) (left (param int64)))))
                  (equal slot (counter_parameter (right (scalar int64) (right (scalar int64) (param int64)))))))))) in
    Q.update view ~params:(pair (scalar verifier) evidence)
      [Q.set replacement (left (param verifier))] ~where:expected

  let validate pool =
    let* affected = Postgres.use pool (fun session ->
      Postgres.exec session update ("", ((0L, ("", "")), (false, (0L, (0L, 0L)))))) in
    if affected = 0 then Ok () else Error Error.Invalid_config

  let stage access {evidence = e; _} replacement =
    let wire = Codec.record_to_string replacement in
    let* affected = Postgres.Work.exec access update
      (wire, ((e.id, (e.email_key, e.verifier)), (e.active, (e.generation, (e.credential_revision, e.lock_slot))))) in
    if affected = 1 then Ok () else Error Error.Conflict
end
