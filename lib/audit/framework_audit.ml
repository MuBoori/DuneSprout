module Purpose = Framework_crypto.Purpose (struct let name = "framework.audit.v1" end) ()
module Signing = Framework_crypto.Signing
module Trace = Framework_core.Trace_id

type key = Purpose.t
let purpose = Purpose.value

let ( let* ) = Option.bind
let lower = function 'a'..'z' -> true | _ -> false
let digit = function '0'..'9' -> true | _ -> false
let bounded ~max text = String.length text >= 1 && String.length text <= max
let checked valid text = if valid text then Some text else None

type code = string
let code = checked (fun t -> bounded ~max:64 t && String.for_all (fun c -> lower c || c = '_') t)
let code_to_string c = c

type operation = string
let operation = checked (fun t -> bounded ~max:64 t && lower t.[0] &&
  String.for_all (fun c -> lower c || digit c || c = '_' || c = ':' || c = '-') t)
let operation_to_string o = o

type application = string
let application = checked (fun t -> bounded ~max:64 t && lower t.[0] &&
  String.for_all (fun c -> lower c || digit c || c = '_' || c = '-') t)
let application_to_string a = a

type version = string
let alphanumeric = function 'a'..'z' | 'A'..'Z' | '0'..'9' -> true | _ -> false
let version = checked (fun t -> bounded ~max:64 t && alphanumeric t.[0] &&
  String.for_all (fun c -> alphanumeric c || String.contains ".+~_-" c) t)
let version_to_string v = v

let valid_login t = String.length t >= 1 && String.length t <= 63 && (lower t.[0] || t.[0] = '_') &&
  String.for_all (fun c -> lower c || digit c || c = '_') t

type signal = Sigint | Sigterm
type outcome = Succeeded | Failed of code | Fatal | Interrupted of signal | Refused of code
type effect_kind = Database_write | Workspace_write | Database_read | External_effect
type environment = Production | Development | Test
type event = Intent | Outcome of { outcome : outcome; exit_status : int }

let hex32 text =
  String.length text = 32 && String.for_all (function '0'..'9' | 'a'..'f' -> true | _ -> false) text

type grant_ref = { grant : string; key_id : Framework_crypto.Key_id.t }
let grant_ref ~grant ~key_id = if hex32 grant then Some {grant; key_id} else None

type draft = {
  application : application;
  version : version;
  operation : operation;
  effect_kind : effect_kind;
  environment : environment;
  event : event;
  trace : Trace.t;
  grant : grant_ref option;
}

let draft ~application ~version ~operation ~effect_kind ~environment ~event ~trace =
  match event with
  | Outcome {exit_status; _} when exit_status < 0 || exit_status > 255 -> None
  | Intent | Outcome _ -> Some {application; version; operation; effect_kind; environment; event; trace;
                               grant = None}

let granted grant (draft : draft) = {draft with grant = Some grant}

type message_version = V1 | V2

(* The v1 format predates grants and the read and external effect kinds. *)
let v1_compatible (d : draft) =
  Option.is_none d.grant &&
  match d.effect_kind with
  | Database_write | Workspace_write -> true
  | Database_read | External_effect -> false

let max_position = 1048576L
let max_time = 253402300799999L
let signature_bytes = 3309

type unsigned = {
  message_version : message_version;
  position : int64;
  time_ms : int64;
  login : string;
  key_id : Framework_crypto.Key_id.t;
  previous : string option;
  draft : draft;
}

let unsigned_at message_version ~position ~time_ms ~login ~key_id ~previous draft =
  let genesis_ok = match previous with
    | None -> position = 1L
    | Some signature -> position > 1L && String.length signature = signature_bytes in
  let version_ok = match message_version with V1 -> v1_compatible draft | V2 -> true in
  if position >= 1L && position <= max_position && time_ms >= 0L && time_ms <= max_time &&
     valid_login login && genesis_ok && version_ok
  then Some {message_version; position; time_ms; login; key_id; previous; draft}
  else None

let unsigned = unsigned_at V1
let unsigned_v2 = unsigned_at V2

(* Labels shared by the message and the stored columns. *)
let effect_label = function
  | Database_write -> "database_write" | Workspace_write -> "workspace_write"
  | Database_read -> "database_read" | External_effect -> "external_effect"
let environment_label = function Production -> "production" | Development -> "development" | Test -> "test"
let signal_label = function Sigint -> "sigint" | Sigterm -> "sigterm"
let phase_label = function Intent -> "intent" | Outcome _ -> "outcome"

(* Outcome tag, code and exit status, each absent for an intent. *)
let outcome_fields = function
  | Intent -> None, None, None
  | Outcome {outcome; exit_status} ->
      let tag, code = match outcome with
        | Succeeded -> "succeeded", None
        | Failed code -> "failed", Some code
        | Fatal -> "fatal", None
        | Interrupted signal -> "interrupted", Some (signal_label signal)
        | Refused code -> "refused", Some code in
      Some tag, code, Some exit_status

let base64url text = Base64.encode_exn ~pad:false ~alphabet:Base64.uri_safe_alphabet text

(* Canonical unpadded base64url of exactly [bytes] decoded bytes. *)
let of_base64url ~bytes text =
  if String.length text <> (bytes * 4 + 2) / 3 ||
     not (String.for_all (fun c -> alphanumeric c || c = '-' || c = '_') text) then None
  else match Base64.decode ~pad:false ~alphabet:Base64.uri_safe_alphabet text with
    | Ok raw when String.length raw = bytes && base64url raw = text -> Some raw
    | Ok _ | Error _ -> None

let magic = function V1 -> "framework.audit.v1" | V2 -> "framework.audit.v2"
let common = ["position"; "time_ms"; "application"; "version"; "operation"; "effect_kind";
              "environment"; "phase"; "outcome"; "code"; "exit_status"; "trace"; "login"; "key_id"]
let names = function
  | V1 -> common @ ["previous"]
  | V2 -> common @ ["grant"; "grant_key"; "previous"]
let absent = function Some value -> value | None -> "-"

let grant_fields = function
  | None -> None, None
  | Some (g : grant_ref) -> Some g.grant, Some (Framework_crypto.Key_id.to_string g.key_id)

let values (u : unsigned) =
  let d = u.draft in
  let tag, code, status = outcome_fields d.event in
  let grant, grant_key = grant_fields d.grant in
  [Int64.to_string u.position; Int64.to_string u.time_ms; d.application; d.version; d.operation;
   effect_label d.effect_kind; environment_label d.environment; phase_label d.event; absent tag;
   absent code; absent (Option.map string_of_int status); Trace.to_string d.trace; u.login;
   Framework_crypto.Key_id.to_string u.key_id] @
  (match u.message_version with V1 -> [] | V2 -> [absent grant; absent grant_key]) @
  [(match u.previous with None -> "genesis" | Some signature -> base64url signature)]

let message u =
  String.concat "\n" (magic u.message_version ::
                      List.map2 (fun name value -> name ^ "=" ^ value) (names u.message_version) (values u))

(* A canonical decimal: 0 or a nonzero digit followed by digits, at most 19
   digits, within [low, high]. *)
let decimal ~low ~high text =
  let n = String.length text in
  if n = 0 || n > 19 || not (String.for_all digit text) || (n > 1 && text.[0] = '0') then None
  else match Int64.of_string_opt text with
    | Some v when v >= low && v <= high -> Some v
    | Some _ | None -> None

let choose table text = List.assoc_opt text table
let effect_kinds = ["database_write", Database_write; "workspace_write", Workspace_write;
                    "database_read", Database_read; "external_effect", External_effect]
let environments = ["production", Production; "development", Development; "test", Test]
let signals = ["sigint", Sigint; "sigterm", Sigterm]

(* Rebuild the event from its three column or message values. *)
let event_of ~phase ~tag ~code:code_value ~status =
  match phase, tag, code_value, status with
  | "intent", None, None, None -> Some Intent
  | "outcome", Some tag, code_value, Some status ->
      let* exit_status = Option.map Int64.to_int (decimal ~low:0L ~high:255L status) in
      let* outcome = match tag, code_value with
        | "succeeded", None -> Some Succeeded
        | "fatal", None -> Some Fatal
        | "failed", Some c -> Option.map (fun c -> Failed c) (code c)
        | "refused", Some c -> Option.map (fun c -> Refused c) (code c)
        | "interrupted", Some s -> Option.map (fun s -> Interrupted s) (choose signals s)
        | _ -> None in
      Some (Outcome {outcome; exit_status})
  | _ -> None

let present = function "-" -> None | value -> Some value

(* The grant columns: both absent, or a canonical nonce and key ID. *)
let grant_of ~grant ~grant_key =
  match grant, grant_key with
  | None, None -> Some None
  | Some grant, Some key ->
      let* key_id = Result.to_option (Framework_crypto.Key_id.make key) in
      Option.map Option.some (grant_ref ~grant ~key_id)
  | Some _, None | None, Some _ -> None

let build ~message_version ~position ~time_ms ~application:a ~version:v ~operation:o ~effect_kind ~environment
    ~phase ~tag ~code ~status ~trace ~login ~key_id ~grant ~grant_key ~previous =
  let* application = application a in
  let* version = version v in
  let* operation = operation o in
  let* effect_kind = choose effect_kinds effect_kind in
  let* environment = choose environments environment in
  let* event = event_of ~phase ~tag ~code ~status in
  let* trace = if String.length trace = 32 then Trace.Adapter.of_storage trace else None in
  let* key_id = Result.to_option (Framework_crypto.Key_id.make key_id) in
  let* grant = grant_of ~grant ~grant_key in
  let* draft = draft ~application ~version ~operation ~effect_kind ~environment ~event ~trace in
  let draft = match grant with Some g -> granted g draft | None -> draft in
  unsigned_at message_version ~position ~time_ms ~login ~key_id ~previous draft

let decode text =
  let version_of first = if first = magic V1 then Some V1 else if first = magic V2 then Some V2 else None in
  match String.split_on_char '\n' text with
  | first :: fields ->
      let* message_version = version_of first in
      let names = names message_version in
      if List.compare_lengths fields names <> 0 then None else
      let* values = List.fold_right2 (fun name line acc ->
        let* acc = acc in
        let prefix = name ^ "=" in
        if String.starts_with ~prefix line then
          Some (String.sub line (String.length prefix) (String.length line - String.length prefix) :: acc)
        else None) names fields (Some []) in
      let* (position, time_ms, application, version, operation, effect_kind, environment, phase, tag, code,
            status, trace, login, key_id), (grant, grant_key, previous) = match values with
        | [position; time_ms; application; version; operation; effect_kind; environment; phase;
           tag; code; status; trace; login; key_id; previous] ->
            Some ((position, time_ms, application, version, operation, effect_kind, environment, phase, tag,
                   code, status, trace, login, key_id), ("-", "-", previous))
        | [position; time_ms; application; version; operation; effect_kind; environment; phase;
           tag; code; status; trace; login; key_id; grant; grant_key; previous] ->
            Some ((position, time_ms, application, version, operation, effect_kind, environment, phase, tag,
                   code, status, trace, login, key_id), (grant, grant_key, previous))
        | _ -> None in
      let* position = decimal ~low:1L ~high:max_position position in
      let* time_ms = decimal ~low:0L ~high:max_time time_ms in
      let* previous = match previous with
        | "genesis" -> Some None
        | encoded -> Option.map Option.some (of_base64url ~bytes:signature_bytes encoded) in
      let* u = build ~message_version ~position ~time_ms ~application ~version ~operation ~effect_kind
          ~environment ~phase ~tag:(present tag) ~code:(present code) ~status:(present status) ~trace ~login
          ~key_id ~grant:(present grant) ~grant_key:(present grant_key) ~previous in
      (* Canonical: the message must be exactly what [message] produces. *)
      if message u = text then Some u else None
  | [] -> None

type signer = {
  runtime : Framework_crypto.runtime;
  key : key Signing.private_key;
  before_sign : unit -> unit;
  (* The derived public key and its pin, when the signer is pinned. Each
     signature is then verified with that public key before it is returned. *)
  public : (key Signing.public_key * string) option;
}

let signer ?(before_sign = ignore) runtime key = {runtime; key; before_sign; public = None}
let signer_key_id signer = Signing.private_key_id signer.key

(* Domain-separated SHA-384 of the raw ML-DSA-65 public key, 96 lowercase hex
   digits. A fingerprint for pinning, not a signature. *)
let key_pin runtime public_key =
  Result.map (fun raw -> Digestif.SHA384.(to_hex (digest_string ("framework.audit.v1.key\000" ^ raw))))
    (Signing.public_key_to_bytes runtime public_key)

let pinned_signer ?(before_sign = ignore) runtime key public_key =
  if Framework_crypto.Key_id.to_string (Signing.private_key_id key) <>
     Framework_crypto.Key_id.to_string (Signing.public_key_id public_key)
  then Error Framework_crypto.Error.Invalid_input
  else Result.map (fun pin -> {runtime; key; before_sign; public = Some (public_key, pin)})
      (key_pin runtime public_key)

let signer_pin signer = Option.map snd signer.public

type stored = {
  message_version : int;
  position : int64;
  time_ms : int64;
  application : string;
  version : string;
  operation : string;
  effect_kind : string;
  environment : string;
  phase : string;
  outcome : string option;
  code : string option;
  exit_status : int64 option;
  trace : string;
  login : string;
  key_id : string;
  grant : string option;
  grant_key : string option;
  signature : string;
}

let version_number = function V1 -> 1 | V2 -> 2

let stored (u : unsigned) signature =
  let d = u.draft in
  let tag, code, status = outcome_fields d.event in
  let grant, grant_key = grant_fields d.grant in
  {message_version = version_number u.message_version; grant; grant_key; position = u.position; time_ms = u.time_ms; application = d.application; version = d.version;
   operation = d.operation; effect_kind = effect_label d.effect_kind;
   environment = environment_label d.environment; phase = phase_label d.event; outcome = tag; code;
   exit_status = Option.map Int64.of_int status; trace = Trace.to_string d.trace; login = u.login;
   key_id = Framework_crypto.Key_id.to_string u.key_id; signature = base64url signature}

let sign signer (u : unsigned) =
  if Framework_crypto.Key_id.to_string u.key_id <>
     Framework_crypto.Key_id.to_string (signer_key_id signer)
  then Error Framework_crypto.Error.Invalid_input else begin
    signer.before_sign ();
    let text = message u in
    match Signing.sign signer.runtime purpose signer.key text with
    | Error _ as e -> e
    | Ok signature ->
        (* A pinned signer proves that its private key matches the pinned
           public key on every signature. *)
        match signer.public with
        | None -> Ok (stored u (Signing.signature_to_bytes signature))
        | Some (public_key, _) ->
            match Signing.verify signer.runtime purpose public_key ~message:text signature with
            | Ok true -> Ok (stored u (Signing.signature_to_bytes signature))
            | Ok false -> Error Framework_crypto.Error.Invalid_input
            | Error _ as e -> e
  end

type reason =
  | Gap | Malformed | Wrong_key | Bad_signature | Beyond_head | Head_mismatch | Time_order | Wrong_login
  | Version_order
type failure = Invalid of { position : int64; reason : reason } | Crypto of Framework_crypto.Error.t

let reason_code = function
  | Gap -> "gap" | Malformed -> "malformed" | Wrong_key -> "wrong_key"
  | Bad_signature -> "bad_signature" | Beyond_head -> "beyond_head" | Head_mismatch -> "head_mismatch"
  | Time_order -> "time_order" | Wrong_login -> "wrong_login" | Version_order -> "version_order"

(* [last] is the previous entry's raw signature, [time] its signed time and
   [version] the highest message version seen; the provisioned head starts
   at time 0. *)
type state = { next : int64; last : string option; time : int64; version : int }
let genesis = { next = 1L; last = None; time = 0L; version = 1 }
let verified state = Int64.pred state.next
let last_signature state = Option.map base64url state.last

let invalid position reason = Error (Invalid {position; reason})

(* Rebuild the signed message from stored columns. *)
let unsigned_of_stored (s : stored) previous =
  let status = Option.map Int64.to_string s.exit_status in
  let* message_version = match s.message_version with 1 -> Some V1 | 2 -> Some V2 | _ -> None in
  build ~message_version ~position:s.position ~time_ms:s.time_ms ~application:s.application ~version:s.version
    ~operation:s.operation ~effect_kind:s.effect_kind ~environment:s.environment ~phase:s.phase
    ~tag:s.outcome ~code:s.code ~status ~trace:s.trace ~login:s.login ~key_id:s.key_id ~grant:s.grant
    ~grant_key:s.grant_key ~previous

let verify_one ~before_verify ~login runtime public_key state (s : stored) =
  let expected = Framework_crypto.Key_id.to_string (Signing.public_key_id public_key) in
  if s.position <> state.next then invalid state.next Gap
  else if s.key_id <> expected then invalid s.position Wrong_key
  else match unsigned_of_stored s state.last, of_base64url ~bytes:signature_bytes s.signature with
    | Some u, Some raw ->
        (match Signing.signature_of_bytes purpose raw with
         | Error _ -> invalid s.position Malformed
         | Ok signature ->
             before_verify ();
             match Signing.verify runtime purpose public_key ~message:(message u) signature with
             | Ok true when s.time_ms < state.time -> invalid s.position Time_order
             | Ok true when s.message_version < state.version -> invalid s.position Version_order
             | Ok true when Option.fold ~none:false ~some:(fun l -> l <> s.login) login ->
                 invalid s.position Wrong_login
             | Ok true -> Ok {next = Int64.succ s.position; last = Some raw; time = s.time_ms;
                              version = s.message_version}
             | Ok false -> invalid s.position Bad_signature
             | Error e -> Error (Crypto e))
    | None, _ | _, None -> invalid s.position Malformed

let verify_page ?(before_verify = ignore) ?login runtime public_key state entries =
  List.fold_left (fun acc entry -> Result.bind acc (fun state ->
    verify_one ~before_verify ~login runtime public_key state entry)) (Ok state) entries

let verify_chain ?before_verify ?login runtime public_key entries =
  Result.map verified (verify_page ?before_verify ?login runtime public_key genesis entries)

let check_head state ~position ~last_signature:head_signature ~last_time_ms =
  if position <> verified state || head_signature <> last_signature state || last_time_ms <> state.time
  then invalid position Head_mismatch else Ok ()
