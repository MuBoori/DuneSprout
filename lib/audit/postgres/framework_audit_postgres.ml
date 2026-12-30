open Framework_db
module P = Postgres
module W = P.Work
module Q = Query
module T = Sql_type
module A = Framework_audit

let ( let* ) = Result.bind

let writer_login = "framework_audit_writer"
let reader_login = "framework_audit_reader"
let writer_binding = Connection_binding.local_runtime ~name:"audit_writer"
  ~setting:"FRAMEWORK_AUDIT_WRITER_DATABASE_URL" ~user:writer_login
let reader_binding = Connection_binding.local_runtime ~name:"audit_reader"
  ~setting:"FRAMEWORK_AUDIT_READER_DATABASE_URL" ~user:reader_login

let max_capacity = 1048576
let max_page = 256
(* Each select stays within the typed query wire budget. *)
let chunk = 32

let num = T.int64
let text bytes = T.text ~max_bytes:bytes ()
let sc = T.scalar
let signature_text = text 4412

let head_table = Q.table "fw_audit_head"
let head_id = Q.column head_table "id" num
let head_position = Q.column head_table "position" num
let head_capacity = Q.column head_table "capacity" num
let head_last = Q.column head_table "last_signature" (T.option signature_text)
let head_time = Q.column head_table "last_time_ms" num
(* Added by the framework add_audit_key_pin migration and set once by the
   installing transaction ([seal]). The writer cannot update it. *)
let head_pin = Q.column head_table "key_fingerprint" (T.option (text 96))
(* Added by add_operator_grants (audit store v2) and set together by the
   installing or upgrading transaction. The writer cannot update them. *)
let head_installation = Q.column head_table "installation" (T.option (text 32))
let head_environment = Q.column head_table "installation_environment" (T.option (text 11))
let head_operator = Q.column head_table "operator_key_fingerprint" (T.option (text 96))

let provision ~capacity =
  if capacity < 1 || capacity > max_capacity then invalid_arg "Framework_audit_postgres.provision capacity";
  Schema.seed_int64_row head_table
    [head_id, 1L; head_position, 0L; head_capacity, Int64.of_int capacity; head_time, 0L]

let head_row = Q.pair (Q.pair (Q.field head_position) (Q.field head_capacity))
    (Q.pair (Q.field head_last) (Q.field head_time))
let read_head = Q.find head_table ~params:(sc num) head_row ~where:(Q.equal head_id (Q.param num))
let pins_row = Q.pair (Q.pair (Q.field head_pin) (Q.field head_operator))
    (Q.pair (Q.field head_installation) (Q.field head_environment))
let read_pins = Q.find head_table ~params:(sc num) pins_row ~where:(Q.equal head_id (Q.param num))
let lock_head = Q.lock_key (Q.Key.unique head_id) (Q.pair head_row pins_row)

(* ((id, expected position), ((pin, operator pin), (installation, environment))):
   pin the unpinned genesis head once. *)
let seal_head =
  let key = T.pair (sc num) (sc num) in
  let o96 = T.option (text 96) and o32 = T.option (text 32) and o11 = T.option (text 11) in
  let values = T.pair (T.pair (sc o96) (sc o96)) (T.pair (sc o32) (sc o11)) in
  let v f = Q.right key f in
  Q.update head_table ~params:(T.pair key values)
    [Q.set head_pin (v (Q.left (Q.left (Q.param o96))));
     Q.set head_operator (v (Q.left (Q.right (sc o96) (Q.param o96))));
     Q.set head_installation (v (Q.right (T.pair (sc o96) (sc o96)) (Q.left (Q.param o32))));
     Q.set head_environment (v (Q.right (T.pair (sc o96) (sc o96)) (Q.right (sc o32) (Q.param o11))))]
    ~where:(Q.and_ (Q.and_ (Q.equal head_id (Q.left (Q.left (Q.param num))))
                      (Q.equal head_position (Q.left (Q.right (sc num) (Q.param num)))))
              (Q.is_null head_pin))

(* (id, (operator pin, (installation, environment))): record the identity
   of an upgraded v1 store once. *)
let upgrade_head =
  let o96 = T.option (text 96) and o32 = T.option (text 32) and o11 = T.option (text 11) in
  let values = T.pair (sc o96) (T.pair (sc o32) (sc o11)) in
  let v f = Q.right (sc num) f in
  Q.update head_table ~params:(T.pair (sc num) values)
    [Q.set head_operator (v (Q.left (Q.param o96)));
     Q.set head_installation (v (Q.right (sc o96) (Q.left (Q.param o32))));
     Q.set head_environment (v (Q.right (sc o96) (Q.right (sc o32) (Q.param o11))))]
    ~where:(Q.and_ (Q.equal head_id (Q.left (Q.param num))) (Q.is_null head_installation))

(* ((id, expected position), (position, (last signature, last time))) *)
let update_head =
  let key = T.pair (sc num) (sc num) in
  let last = T.option signature_text in
  Q.update head_table ~params:(T.pair key (T.pair (sc num) (T.pair (sc last) (sc num))))
    [Q.set head_position (Q.right key (Q.left (Q.param num)));
     Q.set head_last (Q.right key (Q.right (sc num) (Q.left (Q.param last))));
     Q.set head_time (Q.right key (Q.right (sc num) (Q.right (sc last) (Q.param num))))]
    ~where:(Q.and_ (Q.equal head_id (Q.left (Q.left (Q.param num))))
              (Q.equal head_position (Q.left (Q.right (sc num) (Q.param num)))))

let entry_table = Q.table "fw_audit_entry"
let column name scalar = Q.column entry_table name scalar
let e_position = column "position" num
let e_time = column "time_ms" num
let e_application = column "application" (text 64)
let e_version = column "version" (text 64)
let e_operation = column "operation" (text 64)
let e_effect = column "effect_kind" (text 15)
let e_environment = column "environment" (text 11)
let e_phase = column "phase" (text 7)
let e_outcome = column "outcome" (T.option (text 11))
let e_code = column "code" (T.option (text 64))
let e_exit = column "exit_status" (T.option num)
let e_trace = column "trace" (text 32)
let e_login = column "login" (text 63)
let e_key = column "key_id" (text 32)
let e_signature = column "signature" signature_text
let e_message_version = column "message_version" num
let e_grant = column "grant" (T.option (text 32))
(* The same column in a predicate that requires it to equal a grant. *)
let e_grant_value = column "grant" (text 32)
let e_grant_key = column "grant_key" (T.option (text 32))

(* The use table: one row per consumed grant use. *)
let use_table = Q.table "fw_operator_grant_use"
let use_grant = Q.column use_table "grant" (text 32)
let use_ordinal = Q.column use_table "ordinal" num
let use_position = Q.column use_table "position" num
let count_uses = Q.count use_table ~params:(sc (text 32)) ~where:(Q.equal use_grant (Q.param (text 32)))
(* (grant, before): the positions of a grant's uses below [before], newest
   first, one page at a time. *)
let carry_page = 64
let use_positions =
  Q.select use_table ~params:(T.pair (sc (text 32)) (sc num)) (Q.field use_position)
    ~where:(Q.and_ (Q.equal use_grant (Q.left (Q.param (text 32))))
              (Q.compare_value use_position Q.Lt (Q.right (sc (text 32)) (Q.param num))))
    ~order_by:[Q.desc use_position] ~limit:carry_page
let use_params = T.pair (sc (text 32)) (T.pair (sc num) (sc num))
let insert_use = Q.insert_batch use_table ~params:use_params [
  Q.set use_grant (Q.left (Q.param (text 32)));
  Q.set use_ordinal (Q.right (sc (text 32)) (Q.left (Q.param num)));
  Q.set use_position (Q.right (sc (text 32)) (Q.right (sc num) (Q.param num)));
]

(* Eighteen values as seven pairs, the v2 triple and the signature, nested
   to the right. *)
let k1 = T.pair (sc num) (sc num)
let k2 = T.pair (sc (text 64)) (sc (text 64))
let k3 = T.pair (sc (text 64)) (sc (text 15))
let k4 = T.pair (sc (text 11)) (sc (text 7))
let k5 = T.pair (sc (T.option (text 11))) (sc (T.option (text 64)))
let k6 = T.pair (sc (T.option num)) (sc (text 32))
let k7 = T.pair (sc (text 63)) (sc (text 32))
let k8 = T.pair (sc num) (T.pair (sc (T.option (text 32))) (sc (T.option (text 32))))
let entry_params =
  T.pair k1 (T.pair k2 (T.pair k3 (T.pair k4 (T.pair k5 (T.pair k6 (T.pair k7 (T.pair k8 (sc signature_text))))))))
let first s = Q.left (Q.param s)
let second l s = Q.right (sc l) (Q.param s)
let lv1 x = Q.left x
let lv2 x = Q.right k1 (Q.left x)
let lv3 x = Q.right k1 (Q.right k2 (Q.left x))
let lv4 x = Q.right k1 (Q.right k2 (Q.right k3 (Q.left x)))
let lv5 x = Q.right k1 (Q.right k2 (Q.right k3 (Q.right k4 (Q.left x))))
let lv6 x = Q.right k1 (Q.right k2 (Q.right k3 (Q.right k4 (Q.right k5 (Q.left x)))))
let lv7 x = Q.right k1 (Q.right k2 (Q.right k3 (Q.right k4 (Q.right k5 (Q.right k6 (Q.left x))))))
let lv8 x = Q.right k1 (Q.right k2 (Q.right k3 (Q.right k4 (Q.right k5 (Q.right k6 (Q.right k7 (Q.left x)))))))
let lv9 x = Q.right k1 (Q.right k2 (Q.right k3 (Q.right k4 (Q.right k5 (Q.right k6 (Q.right k7 (Q.right k8 x)))))))
let o32 = T.option (text 32)

let insert_entry = Q.insert_batch entry_table ~params:entry_params [
  Q.set e_position (lv1 (first num)); Q.set e_time (lv1 (second num num));
  Q.set e_application (lv2 (first (text 64))); Q.set e_version (lv2 (second (text 64) (text 64)));
  Q.set e_operation (lv3 (first (text 64))); Q.set e_effect (lv3 (second (text 64) (text 15)));
  Q.set e_environment (lv4 (first (text 11))); Q.set e_phase (lv4 (second (text 11) (text 7)));
  Q.set e_outcome (lv5 (first (T.option (text 11))));
  Q.set e_code (lv5 (second (T.option (text 11)) (T.option (text 64))));
  Q.set e_exit (lv6 (first (T.option num))); Q.set e_trace (lv6 (second (T.option num) (text 32)));
  Q.set e_login (lv7 (first (text 63))); Q.set e_key (lv7 (second (text 63) (text 32)));
  Q.set e_message_version (lv8 (first num));
  Q.set e_grant (lv8 (Q.right (sc num) (Q.left (Q.param o32))));
  Q.set e_grant_key (lv8 (Q.right (sc num) (Q.right (sc o32) (Q.param o32))));
  Q.set e_signature (lv9 (Q.param signature_text));
]

let fields a b = Q.pair (Q.field a) (Q.field b)

(* The writer's only entry reads: the trace, phase and grant at a use's
   position and whether an outcome after it already carries that grant (a
   carried grant), and the message version at the head (the upgrade gate). *)
let entry_carry = Q.find entry_table ~params:(sc num) (Q.pair (fields e_trace e_phase) (Q.field e_grant))
    ~where:(Q.equal e_position (Q.param num))
(* (position, (trace, (grant, phase))) *)
let carried_after =
  let rest = T.pair (sc (text 32)) (T.pair (sc (text 32)) (sc (text 7))) in
  Q.exists entry_table ~params:(T.pair (sc num) rest)
    ~where:(Q.and_ (Q.and_ (Q.compare_value e_position Q.Gt (Q.left (Q.param num)))
                      (Q.equal e_trace (Q.right (sc num) (Q.left (Q.param (text 32))))))
              (Q.and_ (Q.equal e_grant_value (Q.right (sc num) (Q.right (sc (text 32)) (Q.left (Q.param (text 32))))))
                 (Q.equal e_phase (Q.right (sc num) (Q.right (sc (text 32)) (Q.right (sc (text 32))
                                                                                 (Q.param (text 7))))))))
let entry_version = Q.find entry_table ~params:(sc num) (Q.field e_message_version)
    ~where:(Q.equal e_position (Q.param num))
let entry_columns tail =
  Q.pair (fields e_position e_time) (Q.pair (fields e_application e_version)
    (Q.pair (fields e_operation e_effect) (Q.pair (fields e_environment e_phase)
      (Q.pair (fields e_outcome e_code) (Q.pair (fields e_exit e_trace)
        (Q.pair (fields e_login e_key) tail))))))
let entry_row = entry_columns
    (Q.pair (Q.pair (Q.field e_message_version) (fields e_grant e_grant_key)) (Q.field e_signature))
(* A v1 store has no message_version, grant or grant_key columns. *)
let entry_row_v1 = entry_columns (Q.field e_signature)

let select_entries = Q.select entry_table ~params:(sc num) entry_row
    ~where:(Q.compare_value e_position Q.Gt (Q.param num)) ~order_by:[Q.asc e_position] ~limit:chunk
let select_entries_v1 = Q.select entry_table ~params:(sc num) entry_row_v1
    ~where:(Q.compare_value e_position Q.Gt (Q.param num)) ~order_by:[Q.asc e_position] ~limit:chunk

let to_params (s : A.stored) =
  ((s.position, s.time_ms), ((s.application, s.version), ((s.operation, s.effect_kind),
    ((s.environment, s.phase), ((s.outcome, s.code), ((s.exit_status, s.trace),
      ((s.login, s.key_id), ((Int64.of_int s.message_version, (s.grant, s.grant_key)), s.signature))))))))

let of_columns ((position, time_ms), ((application, version), ((operation, effect_kind),
    ((environment, phase), ((outcome, code), ((exit_status, trace), ((login, key_id), tail))))))) ~v2 =
  let (message_version, grant, grant_key), signature = v2 tail in
  {A.message_version; position; time_ms; application; version; operation; effect_kind; environment; phase;
   outcome; code; exit_status; trace; login; key_id; grant; grant_key; signature}

(* A stored version outside 1–2 becomes 0, which verification refuses as
   malformed. *)
let of_row row = of_columns row ~v2:(fun ((version, (grant, grant_key)), signature) ->
  ((match version with 1L -> 1 | 2L -> 2 | _ -> 0), grant, grant_key), signature)
let of_row_v1 row = of_columns row ~v2:(fun signature -> (1, None, None), signature)

type error = Full | Busy | Commit_unknown | Unsafe_role | Corrupt | Key_mismatch | Not_installed
  | Already_installed | Unavailable | Grant_unavailable | Grant_mismatch | Grant_expired | Grant_exhausted

let error_code = function
  | Full -> "full" | Busy -> "busy" | Commit_unknown -> "commit_unknown"
  | Unsafe_role -> "unsafe_role" | Corrupt -> "corrupt" | Key_mismatch -> "key_mismatch"
  | Not_installed -> "not_installed" | Already_installed -> "already_installed"
  | Unavailable -> "unavailable" | Grant_unavailable -> "grant_unavailable"
  | Grant_mismatch -> "grant_mismatch" | Grant_expired -> "grant_expired"
  | Grant_exhausted -> "grant_exhausted"

(* Position 1 is the installation entry: operation audit:install, a
   database write, phase outcome, succeeded, exit status 0. No other entry
   names that operation. *)
let install_operation = "audit:install"
let upgrade_operation = "audit:upgrade"

let installation (draft : A.draft) =
  A.operation_to_string draft.operation = install_operation && draft.effect_kind = A.Database_write &&
  match draft.event with
  | A.Outcome {outcome = A.Succeeded; exit_status = 0} -> true
  | A.Outcome {outcome = A.Succeeded | A.Failed _ | A.Fatal | A.Interrupted _ | A.Refused _; exit_status = _}
  | A.Intent -> false

(* The refusal for appending [draft] after [position], if any. *)
let misplaced draft position =
  if position = 0L then (if installation draft then None else Some Not_installed)
  else if A.operation_to_string draft.A.operation = install_operation then Some Already_installed
  else None

let installation_draft = installation

let installation_entry (e : A.stored) =
  e.operation = install_operation && e.effect_kind = "database_write" && e.phase = "outcome" &&
  e.outcome = Some "succeeded" && e.code = None && e.exit_status = Some 0L

type writer = P.pool
type reader = P.pool
let writer pool = pool
let reader pool = pool

type receipt = { position : int64; time_ms : int64 }
type head = { position : int64; capacity : int64; last_signature : string option; last_time_ms : int64 }

let checked_head ((position, capacity), (last_signature, last_time)) =
  if capacity >= 1L && capacity <= Int64.of_int max_capacity && position >= 0L && position <= capacity &&
     last_time >= 0L && (position = 0L) = Option.is_none last_signature
  then Ok ({position; capacity; last_signature; last_time_ms = last_time}, last_time)
  else Error Error.Invalid_data

let decoded_signature = function
  | None -> Ok None
  | Some text ->
      match Base64.decode ~pad:false ~alphabet:Base64.uri_safe_alphabet text with
      | Ok raw when String.length raw = 3309 -> Ok (Some raw)
      | Ok _ | Error _ -> Error Error.Invalid_data

(* One unit of work on the writer login. Its exact privileges are checked on
   the unit's own transaction before any statement. *)
let writer_unit_with probe pool f =
  P.Unit_of_work.run (P.unit_of_work pool) (fun work ->
    let* exact = P.in_work ~pool work probe in
    if not exact then Error Error.Unsafe_role else
    W.with_access ~pool work (fun access ->
      let* login = W.login_is access writer_login in
      if not login then Error Error.Unsafe_role else f access))

let writer_unit pool f = writer_unit_with P.Audit_adapter.writer_exact pool f

let failure = function
  | Error.Unsafe_role -> Unsafe_role
  | Error.Invalid_data -> Corrupt
  | Error.(Invalid_config | Busy | Timeout | Closed | Concurrent_use | Nested_transaction | Rollback_only
           | Conflict | Not_found | Database | Commit_unknown | Unsupported_version) -> Unavailable

(* What the locked write found when it did not commit an entry. *)
type refusal = Moved | Filled | Refused of error

let attempts = 3

type consume = { uses : int; not_before_ms : int64; expires_ms : int64; operator_pin : string;
                 installation : string option }
type grant_use = Consume of consume | Carry of consume

let bounds_of = function Consume c | Carry c -> c

let environment_label = function
  | A.Production -> "production" | A.Development -> "development" | A.Test -> "test"

(* The refusal the head's pins give [draft] when the head is at [position]:
   the audit key pin, then the operator pin and installation identity of
   store v2, the installation environment, and the grant's operator key and
   installation. At position 0 the draft is the installation entry, whose
   trace is the installation and whose grant is a bootstrap grant. *)
let pin_refusal ~pin ~use (draft : A.draft) position ((audit_pin, operator), (installation, environment)) =
  if audit_pin <> Some pin then Some Key_mismatch else
  match operator, installation, environment with
  | None, _, _ | _, None, _ | _, _, None -> Some Grant_unavailable
  | Some operator, Some installation, Some environment ->
      if environment <> environment_label draft.environment then Some Grant_mismatch
      else match Option.map bounds_of use, draft.grant with
        | None, None -> None
        | Some _, None | None, Some _ -> Some Grant_mismatch
        | Some (c : consume), Some _ ->
            if c.operator_pin <> operator then Some Grant_unavailable
            else match c.installation with
              | None when position = 0L -> None
              (* A grant naming the recorded installation before its
                 installation entry is not a mismatch: [misplaced] refuses
                 the draft (Not_installed), unless it is the installation
                 entry itself, which needs a bootstrap grant. *)
              | Some named when named = installation && (position > 0L || not (installation_draft draft)) -> None
              | None | Some _ -> Some Grant_mismatch

(* The installation entry's trace is the installation identity the
   installing transaction recorded. *)
let trace_refusal (draft : A.draft) position ((_, _), (installation, _)) =
  if position = 0L && Some (Framework_core.Trace_id.to_string draft.trace) <> installation then Some Grant_mismatch
  else None

(* Database time decides the grant window: not before [not_before_ms] and
   before [expires_ms]. *)
let window_refusal ~use now =
  match use with
  | Some (Consume c) when now < c.not_before_ms || now >= c.expires_ms -> Some Grant_expired
  | Some (Consume _ | Carry _) | None -> None

(* A carried grant belongs to an outcome. *)
let carry_refusal ~use (draft : A.draft) =
  match use, draft.event with
  | Some (Carry _), A.Intent -> Some Grant_mismatch
  | Some (Carry _), A.Outcome _ | Some (Consume _), _ | None, _ -> None

(* The upgrade gate: once a v1 store is upgraded (its head holds the
   installation identity) and while its head entry is still v1, only the
   audit:upgrade entry may follow, so ordinary drafts are Grant_unavailable
   until the upgrade is recorded. An audit:upgrade draft anywhere else is
   Already_installed. [head_version] is the head entry's message version
   ([None] at position 0). *)
let opening_refusal (draft : A.draft) head_version =
  let upgrade = A.operation_to_string draft.operation = upgrade_operation in
  match head_version with
  | Some 1L -> if upgrade then None else Some Grant_unavailable
  | Some _ | None -> if upgrade then Some Already_installed else None

(* The repair entry of [append_repair]: an audit:upgrade draft past a v2
   head entry, after audit:upgrade re-applied the fixed grants of a current
   store. Every other draft, and any draft while the head entry is still v1,
   is refused. *)
let repair_refusal (draft : A.draft) head_version =
  let upgrade = A.operation_to_string draft.operation = upgrade_operation in
  match head_version with
  | Some 1L -> Some Grant_unavailable
  | Some _ -> if upgrade then None else Some Grant_mismatch
  | None -> Some Not_installed

let grant_of (draft : A.draft) = Option.map (fun (g : A.grant_ref) -> g.grant) draft.grant

let count_used access draft =
  match grant_of draft with
  | Some grant -> W.find access count_uses grant
  | None -> Ok 0L

let exhausted ~use used =
  match use with
  | Some (Consume c) when used >= Int64.of_int c.uses -> Some Grant_exhausted
  | Some (Consume _ | Carry _) | None -> None

let head_version access position =
  if position = 0L then Ok None else W.find_opt access entry_version position

(* A carried grant needs a recorded use of the same grant whose entry is an
   intent with the draft's trace and that grant in its own grant column:
   this invocation's intent consumed it. A use row alone (which a holder of
   the writer credential can insert) is not enough. The newest such intent
   is this invocation's, and only one outcome carries its grant. *)
let carried access (draft : A.draft) =
  match grant_of draft with
  | None -> Ok false
  | Some grant ->
      let trace = Framework_core.Trace_id.to_string draft.trace in
      let rec check = function
        | [] -> Ok false
        | position :: rest ->
            let* row = W.find_opt access entry_carry position in
            match row with
            | Some ((t, "intent"), Some g) when t = trace && g = grant ->
                let* again = W.find access carried_after (position, (trace, (grant, "outcome"))) in
                Ok (not again)
            | Some _ | None -> check rest in
      let rec page before =
        let* positions = W.collect access use_positions (grant, before) in
        let* found = check positions in
        if found then Ok true else
        match List.rev positions with
        | last :: _ when List.length positions = carry_page -> page last
        | _ -> Ok false in
      page Int64.max_int

let carry_check access ~use draft =
  match use with
  | Some (Carry _) ->
      let* found = carried access draft in
      Ok (if found then None else Some Grant_mismatch)
  | Some (Consume _) | None -> Ok None

let consumed access ~use draft =
  match use with
  | Some (Consume _) -> count_used access draft
  | Some (Carry _) | None -> Ok 0L

let first_refusal checks = List.find_map (fun check -> check ()) checks

(* A store installed before add_operator_grants, from the catalog. *)
let v1_store pool =
  match P.use pool (fun session -> P.Audit_adapter.store_v1 session) with
  | Ok v1 -> Ok v1
  | Error error -> Error (failure error)

let append_with ?(probe = P.Audit_adapter.writer_exact) ~opening ?use pool signer draft =
  let writer_unit pool f = writer_unit_with probe pool f in
  match A.signer_pin signer with
  | None -> Error Key_mismatch
  | Some pin ->
  match v1_store pool with
  | Error error -> Error error
  | Ok true -> Error Grant_unavailable
  | Ok false ->
  let rec attempt n =
    if n > attempts then Error Busy else
    let snapshot = writer_unit pool (fun access ->
      let* row = W.find_opt access read_head 1L in
      let* row = Option.to_result ~none:Error.Invalid_data row in
      let* head, last_time = checked_head row in
      let* pins = W.find_opt access read_pins 1L in
      let* pins = Option.to_result ~none:Error.Invalid_data pins in
      let* version = head_version access head.position in
      let* used = consumed access ~use draft in
      let* carry = carry_check access ~use draft in
      let* now = W.wall_now access in
      Ok (head, last_time, pins, version, used, carry, Db_time.to_epoch_ms now)) in
    match snapshot with
    | Error error -> Error (failure error)
    | Ok (head, last_time, pins, version, used, carry, time_ms) ->
        (* The locked write below requires this same position, so the
           placement checked here holds when the entry is written. *)
        match first_refusal [
            (fun () -> pin_refusal ~pin ~use draft head.position pins);
            (fun () -> if head.position >= head.capacity then Some Full else None);
            (fun () -> misplaced draft head.position);
            (fun () -> trace_refusal draft head.position pins);
            (fun () -> opening draft version);
            (fun () -> carry_refusal ~use draft);
            (fun () -> window_refusal ~use time_ms);
            (fun () -> exhausted ~use used);
            (fun () -> carry)] with
        | Some refusal -> Error refusal
        | None ->
        if time_ms < last_time then attempt (n + 1) else
        match decoded_signature head.last_signature with
        | Error error -> Error (failure error)
        | Ok previous ->
            let position = Int64.succ head.position in
            match A.unsigned_v2 ~position ~time_ms ~login:writer_login ~key_id:(A.signer_key_id signer)
                    ~previous draft with
            | None -> Error Corrupt
            | Some unsigned ->
                (* Signed outside every checkout. *)
                match A.sign signer unsigned with
                | Error _ -> Error Unavailable
                | Ok stored ->
                    let refused = ref None in
                    let refuse reason = refused := Some reason; Error Error.Rollback_only in
                    let written = writer_unit pool (fun access ->
                      let* row = W.lock access lock_head 1L in
                      let* row, pins = Option.to_result ~none:Error.Invalid_data row in
                      let* current, current_time = checked_head row in
                      (* The pins are checked under the head lock, before
                         anything is written. *)
                      match pin_refusal ~pin ~use draft current.position pins with
                      | Some error -> refuse (Refused error)
                      | None ->
                      if current.position <> head.position || current.last_signature <> head.last_signature
                         || current_time > time_ms then refuse Moved
                      else if current.position >= current.capacity then refuse Filled else
                      match trace_refusal draft current.position pins with
                      | Some error -> refuse (Refused error)
                      | None ->
                      let* version = head_version access current.position in
                      match first_refusal [(fun () -> opening draft version);
                                           (fun () -> carry_refusal ~use draft)] with
                      | Some error -> refuse (Refused error)
                      | None ->
                      let* now = W.wall_now access in
                      let now = Db_time.to_epoch_ms now in
                      if time_ms > now then refuse Moved else
                      match window_refusal ~use now with
                      | Some error -> refuse (Refused error)
                      | None ->
                      (* Every use of the grant is counted under the head
                         lock, which every append holds, so concurrent
                         consumers see each other's committed uses. *)
                      let* used = consumed access ~use draft in
                      match exhausted ~use used with
                      | Some error -> refuse (Refused error)
                      | None ->
                      (* A carried grant's intent use is found under the
                         head lock too. *)
                      let* carry = carry_check access ~use draft in
                      match carry with
                      | Some error -> refuse (Refused error)
                      | None ->
                      let* changed = W.exec access update_head
                          ((1L, head.position), (position, (Some stored.signature, time_ms))) in
                      if changed <> 1 then refuse Moved else
                      let* inserted = W.insert_batch access insert_entry [to_params stored] in
                      if inserted <> 1 then Error Error.Invalid_data else
                      (* The use row commits with its entry or not at all; a
                         carried grant records none. *)
                      match use, grant_of draft with
                      | Some (Consume _), Some grant ->
                          let* inserted = W.insert_batch access insert_use [grant, (Int64.succ used, position)] in
                          if inserted <> 1 then Error Error.Invalid_data else Ok ()
                      | (Some (Consume _ | Carry _) | None), _ -> Ok ()) in
                    match written, !refused with
                    | Ok (), _ -> Ok {position; time_ms}
                    | Error Error.Commit_unknown, _ -> Error Commit_unknown
                    | Error _, Some Moved -> attempt (n + 1)
                    | Error _, Some Filled -> Error Full
                    | Error _, Some (Refused error) -> Error error
                    | Error Error.Conflict, None -> attempt (n + 1)
                    | Error error, None -> Error (failure error) in
  attempt 1

let append ?use pool signer draft = append_with ~opening:opening_refusal ?use pool signer draft
let append_repair ?use pool signer draft = append_with ~opening:repair_refusal ?use pool signer draft

(* The repair intent consumes its grant before any privilege changes, on a
   writer unit that requires only that the writer hold nothing beyond the
   exact set. Its statements still need every writer privilege except entry
   SELECT (phase, trace, "grant") and use SELECT (position), the only gaps
   a repair restores (an intent consumes a use and carries none, so it never
   reads use positions); a statement that needs another missing privilege
   fails and rolls the unit back. Only an intent, consuming a grant or (outside production) none, is
   admitted here. *)
let append_repair_intent ?use pool signer (draft : A.draft) =
  match use, draft.event with
  | (Some (Consume _) | None), A.Intent ->
      append_with ~probe:P.Audit_adapter.writer_bounded ~opening:repair_refusal ?use pool signer draft
  | Some (Carry _), (A.Intent | A.Outcome _) | (Some (Consume _) | None), A.Outcome _ -> Error Grant_mismatch

let lower_hex text = String.for_all (function '0'..'9' | 'a'..'f' -> true | _ -> false) text
let valid_pin pin = String.length pin = 96 && lower_hex pin
let hex32 text = String.length text = 32 && lower_hex text

(* Whether the store admits ordinary work: a v1 store, and an upgraded store
   whose upgrade entry is not yet recorded, are Grant_unavailable. Reads the
   catalog, then on the writer's own checked transaction the head's pins and
   the head entry's message version. Writes nothing. *)
let admits pool =
  match v1_store pool with
  | Error error -> Error error
  | Ok true -> Error Grant_unavailable
  | Ok false ->
      let probe = writer_unit pool (fun access ->
        let* row = W.find_opt access read_head 1L in
        let* row = Option.to_result ~none:Error.Invalid_data row in
        let* head, _ = checked_head row in
        let* pins = W.find_opt access read_pins 1L in
        let* pins = Option.to_result ~none:Error.Invalid_data pins in
        let* version = head_version access head.position in
        Ok (pins, version)) in
      match probe with
      | Error error -> Error (failure error)
      | Ok ((((_, None), _) | (_, (None, _)) | (_, (_, None))), _) -> Error Grant_unavailable
      | Ok (_, Some 1L) -> Error Grant_unavailable
      | Ok (_, (Some _ | None)) -> Ok ()

let ready_for_install ~writer ~reader =
  let check pool probe = P.use pool (fun session -> P.transaction session (fun () -> probe session)) in
  match check writer P.Audit_adapter.writer_unbound, check reader P.Audit_adapter.reader_unbound with
  | Ok true, Ok true -> Ok ()
  | Ok _, Ok _ | Error Error.Unsafe_role, _ | _, Error Error.Unsafe_role -> Error Unsafe_role
  | Error _, _ | _, Error _ -> Error Unavailable

let absent session = P.Audit_adapter.store_absent session

type window = { not_before_ms : int64; expires_ms : int64 }
type finish_error = Outside_window | Excess_privilege | Database of Framework_db.Error.t

(* Database time decides a grant's window on the installing or upgrading
   transaction itself, before anything else, so a grant that is not valid
   by database time changes nothing. *)
let within session = function
  | None -> Ok ()
  | Some w ->
      match P.Audit_adapter.clock_ms session with
      | Error e -> Error (Database e)
      | Ok now -> if now < w.not_before_ms || now >= w.expires_ms then Error Outside_window else Ok ()

let database result = Result.map_error (fun e -> Database e) result

let seal ?window ~pin ~operator_pin ~installation ~environment session =
  if not (valid_pin pin && valid_pin operator_pin && pin <> operator_pin && hex32 installation) then
    Error (Database Error.Invalid_data) else
  let* () = within session window in
  let* () = database (P.Audit_adapter.grant_store session) in
  let* changed = database (P.exec session seal_head
      ((1L, 0L), ((Some pin, Some operator_pin), (Some installation, Some (environment_label environment))))) in
  if changed = 1 then Ok () else Error (Database Error.Invalid_data)

let first_entry = Q.find entry_table ~params:(sc num)
    (Q.pair (fields e_trace e_environment) (Q.pair (Q.field e_operation) (Q.field e_message_version)))
    ~where:(Q.equal e_position (Q.param num))

let upgrade ?window ~pin ~operator_pin ~installation session =
  if not (valid_pin pin && valid_pin operator_pin && pin <> operator_pin && hex32 installation) then
    Error (Database Error.Invalid_data) else
  let* () = within session window in
  (* The v1 store must already pin this audit key. *)
  let* pins = database (P.find_opt session read_pins 1L) in
  match pins with
  | Some ((Some pinned, None), (None, None)) when pinned = pin -> begin
      let* first = database (P.find_opt session first_entry 1L) in
      match first with
      | Some ((trace, environment), (operation, 1L)) when trace = installation && operation = install_operation ->
          let* () = database (P.Audit_adapter.grant_store session) in
          let* changed = database (P.exec session upgrade_head
              (1L, (Some operator_pin, (Some installation, Some environment)))) in
          if changed = 1 then Ok () else Error (Database Error.Invalid_data)
      | Some _ | None -> Error (Database Error.Invalid_data)
    end
  | Some _ | None -> Error (Database Error.Invalid_data)

(* On a current store whose writer privileges fail the exact check, after
   its repair intent consumed the grant: the head must already pin [pin],
   [operator_pin] and [installation], and the writer must hold nothing
   beyond the exact set; then the fixed grants are applied again, and the
   writer must pass the same bound with them, or the transaction rolls
   back. *)
let repair ~pin ~operator_pin ~installation session =
  if not (valid_pin pin && valid_pin operator_pin && pin <> operator_pin && hex32 installation) then
    Error (Database Error.Invalid_data) else
  let bounded () =
    let* bounded = database (P.Audit_adapter.writer_bounded_named session) in
    if bounded then Ok () else Error Excess_privilege in
  let* pins = database (P.find_opt session read_pins 1L) in
  match pins with
  | Some ((Some pinned, Some operator), (Some recorded, Some _))
    when pinned = pin && operator = operator_pin && recorded = installation ->
      let* () = bounded () in
      let* () = database (P.Audit_adapter.grant_store session) in
      bounded ()
  | Some _ | None -> Error (Database Error.Invalid_data)

(* The head's installation identity, environment and operator pin, all
   absent in a v1 store. *)
type identity = { installation : string option; environment : string option; operator_pin : string option }
type page = { head : head; entries : A.stored list; identity : identity }

let read_identity = Q.find head_table ~params:(sc num)
    (Q.pair (Q.field head_installation) (Q.pair (Q.field head_environment) (Q.field head_operator)))
    ~where:(Q.equal head_id (Q.param num))

let no_identity = { installation = None; environment = None; operator_pin = None }

let read pool ~after =
  if after < 0L then Error Corrupt else
  let result = P.use pool (fun session ->
    P.transaction_at P.Repeatable_read session (fun () ->
      let* exact = P.Audit_adapter.reader_exact session in
      if not exact then Error Error.Unsafe_role else
      let* v1 = P.Audit_adapter.store_v1 session in
      let* row = P.find_opt session read_head 1L in
      let* row = Option.to_result ~none:Error.Invalid_data row in
      let* head, _ = checked_head row in
      let rec gather after acc remaining =
        if remaining = 0 then Ok (List.rev acc) else
        let* entries =
          if v1 then Result.map (List.map of_row_v1) (P.collect session select_entries_v1 after)
          else Result.map (List.map of_row) (P.collect session select_entries after) in
        let acc = List.rev_append entries acc in
        match List.rev entries with
        | last :: _ when List.length entries = chunk -> gather last.A.position acc (remaining - 1)
        | _ -> Ok (List.rev acc) in
      let* entries = gather after [] (max_page / chunk) in
      let* identity =
        if v1 then Ok no_identity else
        let* row = P.find_opt session read_identity 1L in
        match row with
        | Some (installation, (environment, operator_pin)) -> Ok {installation; environment; operator_pin}
        | None -> Error Error.Invalid_data in
      Ok {head; entries; identity})) in
  Result.map_error failure result

type verification = { verified : int64; head : head; installation : string; environment : string;
                      upgraded : bool; head_version : int }

type verify_error =
  | Store of error
  | Chain of A.failure
  | Truncated of { head : int64; expected : int64 }
  | Install_missing
  | Installation_mismatch
  | Grant_use_mismatch

(* The use rows a verified chain must have. A granted intent consumed its
   grant: it has exactly one use row with that grant at its position. An
   outcome follows the newest intent of its trace and carries that intent's
   grant (or none when the intent has none), at most one outcome per
   granted intent, with no use row of its own. An outcome with no intent of
   its trace (the installation and upgrade entries) consumed its grant
   itself. Use rows are unsigned, so verification checks them against the
   signed entries. *)
type grant_uses = {
  intents : (string, string option * bool ref) Hashtbl.t;
  expected : (int64, string) Hashtbl.t;
  mutable consistent : bool;
}

let track uses (e : A.stored) =
  match e.phase with
  | "intent" ->
      Hashtbl.replace uses.intents e.trace (e.grant, ref false);
      Option.iter (fun g -> Hashtbl.replace uses.expected e.position g) e.grant
  | "outcome" -> begin
      match Hashtbl.find_opt uses.intents e.trace with
      | Some (granted, carried) ->
          if e.grant <> granted then uses.consistent <- false
          else if Option.is_some e.grant then
            (if !carried then uses.consistent <- false else carried := true)
      | None -> Option.iter (fun g -> Hashtbl.replace uses.expected e.position g) e.grant
    end
  | _ -> uses.consistent <- false

let select_uses = Q.select use_table ~params:(sc num)
    (Q.pair (Q.field use_grant) (Q.pair (Q.field use_ordinal) (Q.field use_position)))
    ~where:(Q.compare_value use_position Q.Gt (Q.param num)) ~order_by:[Q.asc use_position] ~limit:chunk

let read_uses pool ~after =
  Result.map_error failure (P.use pool (fun session ->
    P.transaction_at P.Repeatable_read session (fun () ->
      let* exact = P.Audit_adapter.reader_exact session in
      if not exact then Error Error.Unsafe_role else P.collect session select_uses after)))

(* Every use row up to [head] matches an expected consumption, with
   ordinals 1, 2, ... per grant in position order, and every expected
   consumption has its row. Rows past [head] belong to entries committed
   after the verified snapshot. *)
let check_uses pool uses ~head =
  let ordinals = Hashtbl.create 64 in
  let matches (grant, (ordinal, position)) =
    match Hashtbl.find_opt uses.expected position with
    | Some expected when expected = grant ->
        let last = Option.value ~default:0L (Hashtbl.find_opt ordinals grant) in
        Hashtbl.remove uses.expected position;
        Hashtbl.replace ordinals grant ordinal;
        ordinal = Int64.succ last
    | Some _ | None -> false in
  let rec page after =
    match read_uses pool ~after with
    | Error error -> Error (Store error)
    | Ok rows ->
        let within = List.filter (fun (_, (_, position)) -> position <= head) rows in
        if not (List.for_all matches within) then Ok false
        else match List.rev rows with
          | (_, (_, last)) :: _ when List.length rows = chunk && last <= head -> page last
          | _ -> Ok (Hashtbl.length uses.expected = 0) in
  page 0L

(* The head's identity against the verified chain: an installed v2 head
   names the position-1 installation entry's trace and environment and
   holds an operator pin; a head without an identity is a v1 store whose
   entries are all v1. *)
let identity_matches (identity : identity) ~installation ~environment ~last_version =
  match identity with
  | {installation = Some i; environment = Some e; operator_pin = Some o} ->
      i = installation && e = environment && valid_pin o
  | {installation = None; environment = None; operator_pin = None} -> last_version = 1
  | {installation = _; environment = _; operator_pin = _} -> false

let verify ?expect_head ?before_verify pool runtime public_key =
  let first = ref None and last_version = ref 0 in
  let uses = {intents = Hashtbl.create 64; expected = Hashtbl.create 64; consistent = true} in
  let rec next state =
    match read pool ~after:(A.verified state) with
    | Error error -> Error (Store error)
    | Ok {head; entries; identity} ->
        (* The page's transaction has ended; signatures are checked now. *)
        let within, beyond = List.partition (fun (e : A.stored) -> e.position <= head.position) entries in
        match A.verify_page ?before_verify ~login:writer_login runtime public_key state within with
        | Error failure -> Error (Chain failure)
        | Ok state ->
            let install_missing = match within with
              | (e : A.stored) :: _ -> e.position = 1L && not (installation_entry e)
              | [] -> false in
            if install_missing then Error Install_missing else
            let () = match within with
              | (e : A.stored) :: _ when e.position = 1L -> first := Some (e.trace, e.environment)
              | _ :: _ | [] -> () in
            let () = match List.rev within with
              | (e : A.stored) :: _ -> last_version := e.message_version
              | [] -> () in
            List.iter (track uses) within;
            match beyond with
            | (e : A.stored) :: _ -> Error (Chain (A.Invalid {position = e.position; reason = A.Beyond_head}))
            | [] when List.length entries = max_page -> next state
            | [] ->
                match A.check_head state ~position:head.position ~last_signature:head.last_signature
                        ~last_time_ms:head.last_time_ms with
                | Error failure -> Error (Chain failure)
                | Ok () ->
                    (* An installed store whose head is still at position 0
                       has no installation entry (an incomplete install). *)
                    if head.position = 0L then Error Install_missing else
                    match expect_head with
                    | Some expected when head.position < expected ->
                        Error (Truncated {head = head.position; expected})
                    | Some _ | None ->
                        match !first with
                        | Some (installation, environment) ->
                            if not (identity_matches identity ~installation ~environment
                                      ~last_version:!last_version)
                            then Error Installation_mismatch
                            else
                              let finish () =
                                Ok {verified = A.verified state; head; installation; environment;
                                    upgraded = Option.is_some identity.installation;
                                    head_version = !last_version} in
                              (* A v1 store has no use table and no grants. *)
                              if Option.is_none identity.installation then
                                (if uses.consistent && Hashtbl.length uses.expected = 0 then finish ()
                                 else Error Grant_use_mismatch)
                              else if not uses.consistent then Error Grant_use_mismatch
                              else begin match check_uses pool uses ~head:head.position with
                                | Error error -> Error error
                                | Ok true -> finish ()
                                | Ok false -> Error Grant_use_mismatch
                              end
                        | None -> Error Install_missing in
  next A.genesis
