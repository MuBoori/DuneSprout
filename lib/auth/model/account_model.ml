open Framework_db
module Q = Query

let email_text = Sql_type.text ~max_bytes:192 ()
let verifier_text = Sql_type.text ~max_bytes:128 ()
let digest_text = Sql_type.text ~max_bytes:43 ()
let bucket_text = Sql_type.text ~max_bytes:256 ()
let number = Sql_type.int64

module Email = struct
  type t = string

  let alphanumeric = function
    | 'a'..'z' | 'A'..'Z' | '0'..'9' -> true
    | _ -> false

  let bounded_word max_length inner word =
    let length = String.length word in
    length > 0 && length <= max_length &&
    alphanumeric word.[0] && alphanumeric word.[length - 1] &&
    String.for_all inner word

  let local_character = function
    | '.' | '_' | '+' | '-' -> true
    | c -> alphanumeric c

  let domain_character c = c = '-' || alphanumeric c

  let has_adjacent_dots s =
    let rec loop i =
      i < String.length s &&
      ((s.[i - 1] = '.' && s.[i] = '.') || loop (i + 1))
    in
    loop 1

  let valid_domain domain =
    match String.split_on_char '.' domain with
    | _ :: _ :: _ as labels -> List.for_all (bounded_word 63 domain_character) labels
    | _ -> false

  let of_string raw =
    let length = String.length raw in
    if length < 3 || length > 192 then None
    else
      match String.split_on_char '@' raw with
      | [local; domain] when bounded_word 64 local_character local &&
                             not (has_adjacent_dots local) && valid_domain domain ->
          Some (String.lowercase_ascii raw)
      | _ -> None

  let to_string email = email
end

let valid_digest digest =
  let base64url = function
    | 'a'..'z' | 'A'..'Z' | '0'..'9' | '-' | '_' -> true
    | _ -> false
  in
  String.length digest = 43 && String.for_all base64url digest &&
  String.contains "AEIMQUYcgkosw048" digest.[42]

let successor value =
  if value < 0L || value = Int64.max_int then Error Error.Invalid_data
  else Ok (Int64.succ value)

let valid_session_generation ~account_id ~generation =
  match account_id with
  | None -> generation = 0L
  | Some id -> id > 0L && generation > 0L

let valid_session_times ~opened ~observed ~idle_end ~absolute_end =
  Db_time.compare opened observed <= 0 &&
  Db_time.compare observed idle_end <= 0 &&
  Db_time.compare idle_end absolute_end <= 0

module Account = struct
  let table = Q.table "fw_accounts"
  let id = Q.column table "id" number
  let by_id = Q.Key.identity id
  let email = Q.column table "email_key" email_text
  let by_email = Q.Key.unique email
  let verifier = Q.column table "verifier" verifier_text
  let active = Q.column table "active" Sql_type.bool
  let generation = Q.column table "generation" number
  let credential_revision = Q.column table "credential_revision" number
  let lock_slot = Q.column table "lock_slot" number
end

module Session = struct
  let table = Q.table "fw_sessions"
  let id = Q.column table "id" number
  let by_id = Q.Key.identity id
  let digest = Q.column table "session_digest" digest_text
  let by_digest = Q.Key.unique digest
  let csrf_digest = Q.column table "csrf_digest" digest_text
  let account_id = Q.column table "account_id" (Sql_type.option number)
  let generation = Q.column table "generation" number
  let revision = Q.column table "revision" number
  let opened = Q.column table "opened_ms" Db_time.scalar
  let observed = Q.column table "observed_ms" Db_time.scalar
  let idle_end = Q.column table "idle_end_ms" Db_time.scalar
  let absolute_end = Q.column table "absolute_end_ms" Db_time.scalar
end

module Session_gate = struct
  let table = Q.table "fw_session_gate"
  let key = Q.column table "gate_key" number
  let by_key = Q.Key.unique key
  let version = Q.column table "version" number
  let capacity = Q.column table "capacity" number
  let physical = Q.column table "physical" number
  let floor = Q.column table "floor_ms" Db_time.scalar
end

type quota_tables = {
  gate : Q.table;
  gate_id : int64 Q.column;
  gate_key : int64 Q.Key.t;
  generation : int64 Q.column;
  physical : int64 Q.column;
  capacity : int64 Q.column;
  width_ms : int64 Q.column;
  global_limit : int64 Q.column;
  peer_limit : int64 Q.column;
  identifier_limit : int64 Q.column;
  floor : Db_time.t Q.column;
  buckets : Q.table;
  key : string Q.column;
  by_key : string Q.Key.t;
  attempts : int64 Q.column;
  expires : Db_time.t Q.column;
}

let quota_tables gate_name buckets_name =
  let gate = Q.table gate_name and buckets = Q.table buckets_name in
  let gate_number name = Q.column gate name number in
  let gate_id = gate_number "id" and key = Q.column buckets "key" bucket_text in
  {
    gate; gate_id; gate_key = Q.Key.unique gate_id;
    generation = gate_number "generation"; physical = gate_number "physical";
    capacity = gate_number "capacity"; width_ms = gate_number "width_ms";
    global_limit = gate_number "global_limit"; peer_limit = gate_number "peer_limit";
    identifier_limit = gate_number "identifier_limit"; floor = Q.column gate "floor_ms" Db_time.scalar;
    buckets; key; by_key = Q.Key.unique key;
    attempts = Q.column buckets "attempts" number; expires = Q.column buckets "expires" Db_time.scalar;
  }

let form_tables = quota_tables "fw_form_gate" "fw_form_buckets"
let login_tables = quota_tables "fw_login_gate" "fw_login_buckets"

let recovery_request_tables = quota_tables "fw_recovery_request_gate" "fw_recovery_request_buckets"
let recovery_redeem_tables = quota_tables "fw_recovery_redeem_gate" "fw_recovery_redeem_buckets"

let registration_request_tables = quota_tables "fw_registration_request_gate" "fw_registration_request_buckets"
let registration_verify_tables = quota_tables "fw_registration_verify_gate" "fw_registration_verify_buckets"

module Policy = struct
  type quota = {
    generation : int64;
    capacity : int;
    width_ms : int64;
    global_limit : int;
    peer_limit : int;
    identifier_limit : int;
    sweep_size : int;
  }

  let form = {generation = 1L; capacity = 256; width_ms = 60000L;
              global_limit = 120; peer_limit = 20; identifier_limit = 1; sweep_size = 8}
  let login = {form with global_limit = 60; peer_limit = 12; identifier_limit = 5}
  let recovery_request = {form with global_limit = 30; peer_limit = 8; identifier_limit = 3}
  let recovery_redeem = {form with global_limit = 24; peer_limit = 8}
  let registration_request = {form with global_limit = 30; peer_limit = 8; identifier_limit = 3}
  let registration_verify = {form with global_limit = 24; peer_limit = 8}
  let session_version = 1L
  let session_capacity = 256L
  let gate_id = 1L

  let span n =
    match Db_time.span_ms n with
    | Ok span -> span
    | Error _ -> invalid_arg "invalid fixed account lifetime"

  let anonymous_idle = span 600000L
  let anonymous_absolute = span 1800000L
  let authenticated_idle = span 900000L
  let authenticated_absolute = span 28800000L
end
