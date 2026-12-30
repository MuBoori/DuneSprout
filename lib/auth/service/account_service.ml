open Framework_http_internal
module B = Reply.Browser_output
module Session = Framework_crypto.Purpose(struct let name = "framework.accounts.session.v1" end)()
module Csrf = Framework_crypto.Purpose(struct let name = "framework.accounts.csrf.v1" end)()
type session = Session.t Framework_crypto.Token.t
type csrf = Csrf.t Framework_crypto.Token.t
type delivery = {
  session_cookie_value : session -> (B.session_value, Framework_crypto.Error.t) result;
  csrf_value : csrf -> (B.csrf_value, Framework_crypto.Error.t) result;
}
module Input = Account_input
open Framework_db
module R = Session_repository
module Token = Framework_crypto.Token
let ( let* ) = Result.bind

module Candidate = Framework_crypto_internal.Password.Candidate

type password_policy =
  | Current of Framework_crypto.Password.record
  | Mixed of {dummies : Candidate.dummies; promote : bool}

type recent_purpose = {id:string; marker:unit ref}
type recent_declaration = recent_purpose
type server = {pool : Postgres.pool; admission : Admission.t; tokens : Framework_crypto.runtime;
               passwords : Framework_crypto.runtime; password_policy : password_policy; recent_purposes : recent_purpose list}
module Flash = struct type notice = R.Flash.notice = Signed_in end

type destinations = {login_target : B.clean_target; home_target : B.clean_target;
                     login_form : B.form_document; logout_form : B.form_document;
                     login_flash : (Flash.notice * B.form_document) option}
type environment = {server : server; destinations : destinations; delivery : delivery}
type t = {frame : Input.frame; mutable environment : environment option}

let create_server ~pool ~admission ~token_runtime ~password_runtime password_policy =
  if token_runtime == password_runtime then Error Error.Invalid_config else
  let* () = Admission.validate_pool admission pool in
  let* () = R.validate pool in
  Ok {pool; admission; tokens = token_runtime; passwords = password_runtime; password_policy; recent_purposes=[]}

let create ~pool ~admission ~token_runtime ~password_runtime ~dummy =
  create_server ~pool ~admission ~token_runtime ~password_runtime (Current dummy)

let create_mixed ~pool ~admission ~token_runtime ~password_runtime ~dummy_input ~promote =
  if token_runtime == password_runtime then Error Error.Invalid_config else
  let* () = if promote then Account_credentials.Rehash.validate pool else Ok () in
  let* dummies = Result.map_error (fun _ -> Error.Invalid_config)
    (Candidate.prepare_dummies password_runtime dummy_input) in
  create_server ~pool ~admission ~token_runtime ~password_runtime (Mixed {dummies; promote})

let enable_recent ~purposes server =
  let labels = List.map (fun purpose -> purpose.id) purposes in
  if labels = [] || List.length labels > 16 ||
     List.length (List.sort_uniq String.compare labels) <> List.length labels
  then Error Error.Invalid_config else
  let* () = R.Recent.validate server.pool in
  Ok {server with recent_purposes=purposes}

let permits_recent server purpose =
  List.exists (fun allowed -> allowed.marker == purpose.marker) server.recent_purposes

let destinations ~login_target ~home_target ~login_form ~logout_form =
  {login_target; home_target; login_form; logout_form; login_flash=None}

let with_login_flash destinations ~notice ~form =
  {destinations with login_flash=Some (notice,form)}

let enter server scope destinations delivery fn =
  Input.with_frame scope (fun frame ->
    let view = {frame; environment = Some {server; destinations; delivery}} in
    Fun.protect (fun () -> fn view) ~finally:(fun () -> view.environment <- None))

let consume view scope attempt binding =
  Input.consume view.frame scope attempt binding;
  match view.environment with Some env -> env | None -> raise Scope.Invalid_scope

type predecessor = No_pair | Rotated of R.snapshot * Account_credentials.version
type committed_issue = Issue of Input.binding * predecessor * R.snapshot * delivery * B.clean_target * session * csrf
type committed_clear = Clear of Input.binding * R.snapshot * B.clean_target
type approved_form = Approved_form of Input.binding * R.snapshot * delivery * B.form_document * csrf
type approved_redirect = Approved_redirect of Input.binding * R.snapshot * B.clean_target
type result_form = Issued of committed_issue | Form of approved_form | Redirect of approved_redirect

let checked attempt (binding : Input.binding) =
  let scope = binding.frame.scope in
  Input.check binding scope attempt;
  scope
let issue_view attempt (Issue (binding, _, _, delivery, target, session, csrf)) =
  checked attempt binding, delivery, target, session, csrf
let form_view attempt (Approved_form (binding, _, delivery, form, csrf)) =
  checked attempt binding, delivery, form, csrf
let redirect_view attempt (Approved_redirect (binding, _, target)) = checked attempt binding, target

let live binding = ignore (checked binding.Input.attempt binding)
let outside binding operation =
  live binding;
  let value = operation () in
  live binding;
  Result.map_error (fun _ -> Reply.Unavailable) value

(* No receipt is constructed inside either callback. Work checks the frame
   again before returning so a revoked operation rolls back provisional writes. *)
let transaction binding pool operation =
  outside binding (fun () ->
    Postgres.Unit_of_work.run (Postgres.unit_of_work pool) (fun context ->
      Postgres.Work.with_access ~pool context (fun work ->
        live binding;
        let answer = operation {R.access = work; check = (fun () -> live binding)} in
        live binding;
        answer)))

let absent = function
  | Ok result -> Ok (Some result)
  | Error Error.Not_found -> Ok None
  | Error _ as error -> error

let admitted binding reserve =
  let* decision = outside binding reserve in
  match decision with
  | Admission.Admitted -> Ok ()
  | Admission.Exhausted seconds ->
      (match Reply.retry_after seconds with Some retry -> Error (Reply.Rate_limited retry)
       | None -> Error Reply.Unavailable)

let mint binding tokens purpose =
  let* token = outside binding (fun () -> Token.create tokens purpose) in
  let* digest = outside binding (fun () -> Token.digest tokens token) in
  Ok (token, Token.digest_to_string digest)

let issue env binding peer =
  let {pool; admission; tokens; _} = env.server in
  let* () = admitted binding (fun () -> Admission.reserve_form admission ~peer) in
  let* session, digest = mint binding tokens Session.value in
  let* csrf, csrf_digest = mint binding tokens Csrf.value in
  let* () = transaction binding pool R.sweep in
  let* row = transaction binding pool (R.allocate ~digest ~csrf_digest) in
  Ok (Issued (Issue (binding, No_pair, row, env.delivery, env.destinations.login_target, session, csrf)))

let verify ?submitted env binding (pair : Input.pair) =
  let {pool; tokens; _} = env.server in
  let* session = outside binding (fun () -> Token.parse tokens Session.value pair.session) in
  let* csrf = outside binding (fun () -> Token.parse tokens Csrf.value pair.csrf) in
  let* digest = outside binding (fun () -> Token.digest tokens session) in
  let* candidate = outside binding (fun () -> R.find ~check:(fun () -> live binding) pool (Token.digest_to_string digest)) in
  let* row = Option.to_result ~none:Reply.Denied candidate in
  let matches purpose handle wire =
    let* stored = outside binding (fun () -> Token.digest_of_string purpose wire) in
    outside binding (fun () -> Token.matches tokens handle stored) in
  let* session_ok = matches Session.value session row.digest in
  let* csrf_ok = matches Csrf.value csrf row.csrf_digest in
  if not (session_ok && csrf_ok) then Error Reply.Denied else
  match submitted with
  | None -> Ok (row, csrf)
  | Some field ->
      let* posted = outside binding (fun () -> Token.parse tokens Csrf.value field) in
      let* valid = matches Csrf.value posted row.csrf_digest in
      if valid then Ok (row, csrf) else Error Reply.Denied

let read env binding pair operation =
  let* row, csrf = verify env binding pair in
  let* outcome = transaction binding env.server.pool (fun work -> R.authorize work operation row) in
  match outcome with
  | R.Denied -> Error Reply.Denied
  | Anonymous_form -> Ok (Form (Approved_form (binding, row, env.delivery, env.destinations.login_form, csrf)))
  | Authenticated_redirect -> Ok (Redirect (Approved_redirect (binding, row, env.destinations.home_target)))
  | Logout_form (current,notice) ->
      let document = match env.destinations.login_flash,notice with
        | Some (expected, form), Some notice when expected = notice -> form
        | _ -> env.destinations.logout_form in
      Ok (Form (Approved_form (binding, current, env.delivery, document, csrf)))

let login_form view scope attempt (input : Input.form_get) =
  let env = consume view scope attempt input.binding in
  match input.cookies with
  | None -> issue env input.binding input.peer
  | Some pair -> read env input.binding pair R.Login_form

let home view scope attempt (Input.Home (binding, pair)) =
  let env = consume view scope attempt binding in
  let kind = if Option.is_some env.destinations.login_flash then R.Home_flash else R.Home in
  let* approved = read env binding pair kind in
  match approved with Form form -> Ok form | Redirect _ | Issued _ -> Error Reply.Unavailable

let clear_view attempt (Clear (binding, _, target)) = checked attempt binding, target

let login view scope attempt (Input.Login (binding, pair, submitted, email, password, peer)) =
  let env = consume view scope attempt binding in
  let {pool; admission; tokens; passwords; password_policy; _} = env.server in
  let* row, _ = verify ~submitted env binding pair in
  let* preliminary = transaction binding pool (fun work -> R.authorize work R.Login_form row) in
  if preliminary <> R.Anonymous_form then Error Reply.Denied else
  let* () = admitted binding (fun () -> Admission.reserve_login admission ~peer ~identifier:email) in
  let* candidate = outside binding (fun () -> Postgres.use pool (fun session ->
    R.checked (fun () -> live binding) (fun () -> Account_credentials.read_candidate session email))) in
  let decode = match password_policy with
    | Current _ -> Account_credentials.decode_candidate
    | Mixed _ -> Account_credentials.decode_mixed_candidate in
  let account = Option.map decode candidate in
  let eligible = Option.bind account Account_credentials.eligible_record in
  let* verification = outside binding (fun () -> match password_policy with
    | Current dummy ->
        let* matched = Framework_crypto.Password.verify passwords password (Option.value eligible ~default:dummy) in
        Ok (if matched then Candidate.Accepted else Candidate.Rejected)
    | Mixed {dummies; promote} ->
        let promote = promote && Option.exists Account_credentials.Rehash.can_advance account in
        Candidate.verify_and_prepare passwords ~dummies ~promote password eligible) in
  match account, eligible, verification with
  | Some account, Some _, (Candidate.Accepted | Candidate.Upgrade _) ->
      let upgrade = match verification with Candidate.Upgrade record -> Some record | _ -> None in
      let* session, digest = mint binding tokens Session.value in
      let* csrf, csrf_digest = mint binding tokens Csrf.value in
      let flash = Option.map fst env.destinations.login_flash in
      let* rotated = transaction binding pool (fun work -> R.rotate work account row ~upgrade ~digest ~csrf_digest ~flash) in
      let* successor = Option.to_result ~none:Reply.Denied rotated in
      let predecessor = Rotated (row, Account_credentials.version account) in
      Ok (Issue (binding, predecessor, successor, env.delivery, env.destinations.home_target, session, csrf))
  | _ -> Error Reply.Denied

let logout view scope attempt (Input.Logout (binding, pair, submitted)) =
  let env = consume view scope attempt binding in
  let* row, _ = verify ~submitted env binding pair in
  let* revoked = transaction binding env.server.pool (fun work -> R.revoke work row) in
  match revoked with
  | Some deleted -> Ok (Clear (binding, deleted, env.destinations.login_target))
  | None -> Error Reply.Denied

module Recovery = struct
  let with_anonymous ?submitted view scope attempt binding pair run =
    let env = consume view scope attempt binding in
    let* verified,csrf = verify ?submitted env binding pair in
    let* authorization = transaction binding env.server.pool (fun work -> R.authorize work R.Login_form verified) in
    match authorization with
    | R.Anonymous_form ->
        let approve document = Approved_form (binding,verified,env.delivery,document,csrf) in
        run approve
    | R.Denied | Authenticated_redirect | Logout_form _ -> Error Reply.Denied

  let form view scope attempt (Input.Recipient_read (binding,pair,_)) document =
    with_anonymous view scope attempt binding pair (fun approve -> Ok (approve document))

  let submit view scope attempt (Input.Recovery_post (binding,pair,submitted,peer,fields)) run =
    with_anonymous ~submitted view scope attempt binding pair (fun _ -> run peer fields)
end

module Recipient = struct
  type read
  type change
  type running = {work:Postgres.Unit_of_work.t; mutable authorized:bool}
  type state = {pool:Postgres.pool; account_pool:Postgres.pool; binding:Input.binding; verified:R.snapshot; delivery:delivery; csrf:csrf;
                recent:recent_purpose option; mutable running:running option}
  type 'mode grant = {
    owner:Eio.Private.Fiber_context.t; domain:Domain.id; state:state option Atomic.t;
  }

  let owner () = Effect.perform Eio.Private.Effects.Get_context
  let with_grant ?submitted ?recent ~pool view scope attempt binding pair run =
    let env = consume view scope attempt binding in
    if (Option.exists (fun purpose -> not (permits_recent env.server purpose)) recent) ||
       not (Postgres.Shared_tenant.same_database env.server.pool pool) then Error Reply.Denied else
    let* verified,csrf = verify ?submitted env binding pair in
    match verified.account_id with
    | None -> Error Reply.Denied
    | Some _ ->
        let* verified = match recent with
          | None ->
              let* preflight = transaction binding env.server.pool (fun work -> R.authorize work R.Home verified) in
              (match preflight with
               | R.Logout_form (row,_) -> Ok row
               | Denied | Anonymous_form | Authenticated_redirect -> Error Reply.Denied)
          | Some purpose ->
              let* preflight = transaction binding env.server.pool (fun work ->
                absent (R.Recent.authorize work verified purpose.id)) in
              Option.to_result ~none:Reply.Denied
                (Option.map (fun (current,_,_,_) -> current) preflight) in
        let state = {pool;account_pool=env.server.pool;binding;verified;delivery=env.delivery;csrf;recent;running=None} in
        let grant = {owner=owner ();domain=Domain.self ();state=Atomic.make (Some state)} in
        Fun.protect ~finally:(fun () -> Atomic.set grant.state None) (fun () -> run grant)

  let with_reader ~pool view scope attempt (Input.Recipient_read (binding,pair,input)) run =
    with_grant ~pool view scope attempt binding pair (fun grant ->
      if Ingress.json_api_acceptable input = Some false then Error Reply.Not_acceptable else run grant)
  let with_post_reader ~pool view scope attempt (Input.Recipient_post_read (binding,pair,submitted)) =
    with_grant ~submitted ~pool view scope attempt binding pair
  let with_change ~pool view scope attempt (Input.Recipient_change (binding,pair,submitted)) =
    with_grant ~submitted ~pool view scope attempt binding pair

  let with_decoded_form ~pool ~form view scope attempt input run =
    let* binding,pair,submitted,values = Input.prepare_recipient_form ~form scope attempt input in
    with_grant ~submitted ~pool view scope attempt binding pair (fun grant ->
      run grant (Input.decode_form form values))

  let with_form_feedback ~pool ~form view scope attempt input run =
    with_decoded_form ~pool ~form view scope attempt input (fun grant decoded ->
      let fields = Result.map_error (List.map (fun error -> error.Framework_core.Validation.field)) decoded in
      run grant fields)

  let with_recipient_form ~pool ~form view scope attempt input run =
    with_decoded_form ~pool ~form view scope attempt input (fun grant decoded ->
      let* value = Result.map_error (fun _ -> Reply.Invalid_input) decoded in
      run grant value)

  let with_form_reader = with_recipient_form
  let with_form_change = with_recipient_form

  let use grant f = match Atomic.get grant.state with
    | Some state when grant.domain = Domain.self () && grant.owner == owner () ->
        (try live state.binding; f state with Scope.Invalid_scope -> Error Error.Closed)
    | _ -> Error Error.Closed

  type read_admission = {
    policy : Framework_http_internal.Declaration.rate_limit;
    charge : Framework_http_internal.Declaration.rate_limit ->
      account_authority:Postgres.database_authority -> account_id:int64 ->
      (unit, Reply.terminal_denial) result;
  }

  let read_admission ~policy charge =
    let module D = Framework_http_internal.Declaration in
    if policy.D.key <> D.Verified_account then Error D.Invalid_declaration
    else Ok {policy;charge}

  let limited_read admission =
    Framework_http_internal.Declaration.protected_account_rate_limited_get ~limit:admission.policy

  let admit_read admission grant =
    match use grant (fun state ->
      match state.verified.account_id with
      | Some account_id when account_id > 0L ->
          let account_authority = Postgres.database_authority state.account_pool in
          Ok (admission.charge admission.policy ~account_authority ~account_id)
      | _ -> Error Error.Invalid_data) with
    | Error _ -> Error Reply.Denied
    | Ok result -> result

  let read_only grant = {owner=grant.owner;domain=grant.domain;state=grant.state}

  let approve_form grant document =
    use grant (fun s -> Ok (Approved_form (s.binding,s.verified,s.delivery,document,s.csrf)))
    |> Result.map_error (fun _ -> Reply.Denied)

  let auth state work =
    Postgres.Work.with_access ~pool:state.pool work (fun access ->
      let work = {R.access;check=(fun () -> live state.binding)} in
      match state.recent with
      | None -> R.recipient work state.verified
      | Some purpose -> Result.map (fun (_,id,generation,revision) -> id,generation,revision)
          (R.Recent.authorize work state.verified purpose.id))

  let with_identity ~pool ~work grant f =
    Postgres.Work.guard ~pool work (fun () ->
      use grant (fun state ->
        match state.running with
        | Some run when state.pool == pool && run.work == work ->
            let* recipient_id, generation, credential_revision = auth state work in
            let* value = f ~recipient_id ~generation ~credential_revision in
            live state.binding;
            run.authorized <- true; Ok value
        | _ -> Error Error.Closed))

  let with_owner ~pool ~work grant f =
    with_identity ~pool ~work grant (fun ~recipient_id ~generation:_ ~credential_revision:_ -> f ~recipient_id)

  let run grant f =
    use grant (fun state ->
      match state.running with
      | Some outer ->
          Postgres.Work.rollback_veto outer.work (); Error Error.Nested_transaction
      | None ->
          Postgres.Unit_of_work.run (Postgres.unit_of_work state.pool) (fun work ->
            let run = {work;authorized=false} in
            state.running <- Some run;
            Fun.protect ~finally:(fun () -> state.running <- None) (fun () ->
              let* value = f work in
              if not run.authorized then Error Error.Closed else
              let* _ = auth state work in
              live state.binding; Ok value)))

  let run_owned ~pool grant f =
    run grant (fun work ->
      with_owner ~pool ~work grant (fun ~recipient_id -> f work recipient_id))

  let access_owned ~pool grant f =
    run_owned ~pool grant (fun work owner ->
      Postgres.Work.with_access ~pool work (fun access -> f access owner))
end

module Recent = struct
  type 'purpose purpose = recent_purpose
  module Purpose (Name : sig val id : string end) () = struct
    type t
    let value = {id=Identifier.name (Identifier.make Name.id);marker=ref ()}
  end
  module Email = Purpose (struct let id = "sign_in_email" end) ()
  module Expiry = Purpose (struct let id = "current_session_expiry" end) ()
  type email = Email.t
  type expiry = Expiry.t
  let email = Email.value
  let expiry = Expiry.value
  let declaration purpose = purpose

  type 'purpose confirmation = Confirmed of Input.binding

  let service purpose view scope attempt binding =
    let env = consume view scope attempt binding in
    if permits_recent env.server purpose then Ok env else Error Reply.Denied

  let form purpose view scope attempt (Input.Recipient_read (binding,pair,_)) document =
    let* env = service purpose view scope attempt binding in
    let* row,csrf = verify env binding pair in
    let* current = transaction binding env.server.pool (fun work ->
      absent (R.recipient_evidence work row)) in
    let* current,_,_,_,_ = Option.to_result ~none:Reply.Denied current in
    Ok (Approved_form (binding,current,env.delivery,document,csrf))

  let confirm purpose view scope attempt (Input.Recovery_post (binding,pair,submitted,peer,fields)) =
    let* env = service purpose view scope attempt binding in
    let* password = match fields with
      | ["password", value] -> Result.map_error (fun _ -> Reply.Invalid_input) (Framework_crypto.Password.input value)
      | _ -> Error Reply.Invalid_input in
    let {pool; admission; passwords; password_policy; _} = env.server in
    let* row,_ = verify ~submitted env binding pair in
    let* identity = transaction binding pool (fun work -> absent (R.recipient work row)) in
    let* id,_,_ = Option.to_result ~none:Reply.Denied identity in
    let* credentials = outside binding (fun () -> Postgres.use pool (fun session ->
      R.checked (fun () -> live binding) (fun () -> Account_credentials.read_candidate_id session id))) in
    let* candidate,email = Option.to_result ~none:Reply.Denied credentials in
    let* () = admitted binding (fun () -> Admission.reserve_login admission ~peer ~identifier:email) in
    let decode = match password_policy with
      | Current _ -> Account_credentials.decode_candidate
      | Mixed _ -> Account_credentials.decode_mixed_candidate in
    let account = decode candidate in
    let eligible = Account_credentials.eligible_record account in
    let* valid = outside binding (fun () -> match password_policy with
      | Current dummy -> Framework_crypto.Password.verify passwords password (Option.value eligible ~default:dummy)
      | Mixed {dummies; _} ->
          Result.map (function Candidate.Accepted -> true | Candidate.Rejected | Candidate.Upgrade _ -> false)
            (Candidate.verify_and_prepare passwords ~dummies ~promote:false password eligible)) in
    if not valid || Option.is_none eligible then Error Reply.Denied else
    let* confirmed = transaction binding pool (fun work -> absent (R.Recent.confirm work row account purpose.id)) in
    let* () = Option.to_result ~none:Reply.Denied confirmed in
    Ok (Confirmed binding)

  let confirmed_scope attempt (Confirmed binding) = checked attempt binding

  let read purpose view scope attempt (Input.Recipient_read (binding,pair,_)) projection =
    let* env = service purpose view scope attempt binding in
    let* row,_ = verify env binding pair in
    let* value = transaction binding env.server.pool (fun work ->
      absent (let* current,id,_,_ = R.Recent.authorize work row purpose.id in projection work current id)) in
    Option.to_result ~none:Reply.Denied value

  let read_email view scope attempt data =
    read email view scope attempt data (fun work _ id -> R.Recent.sign_in_email work id)

  let read_expiry view scope attempt data =
    read expiry view scope attempt data (fun _ current _ ->
      Ok (Int64.to_string (Db_time.to_epoch_ms current.R.idle_end)))

  type ('purpose,'mode) grant = 'mode Recipient.grant
  let with_reader ~pool purpose view scope attempt (Input.Recipient_read (binding,pair,_)) =
    Recipient.with_grant ~recent:purpose ~pool view scope attempt binding pair
  let with_change ~pool purpose view scope attempt (Input.Recipient_change (binding,pair,submitted)) =
    Recipient.with_grant ~recent:purpose ~submitted ~pool view scope attempt binding pair
  let run = Recipient.run
  let with_owner = Recipient.with_owner
end

module Shared_tenant = struct
  module Db = Postgres.Shared_tenant
  type binding = {data:Postgres.pool; bridge:Db.binding}
  let bind ~data ~issuer layout = Result.map (fun bridge -> {data;bridge}) (Db.bind ~data ~issuer layout)
  let run_with_identity enter grant data bridge ~tenant callback =
    Recipient.use grant (fun state ->
      if state.pool != data || not (Db.same_database state.account_pool data)
      then Error Error.Invalid_config else
      Recipient.run grant (fun work -> Recipient.with_identity ~pool:data ~work grant
        (fun ~recipient_id ~generation ~credential_revision ->
          enter bridge work ~verified_actor:recipient_id ~generation ~credential_revision ~tenant callback)))

  let run enter =
    run_with_identity (fun bridge work ~verified_actor ~generation:_ ~credential_revision:_ ->
      enter bridge work ~verified_actor)

  let read grant binding = run Db.with_read grant binding.data binding.bridge
  type read_admission = {
    policy : Framework_http_internal.Declaration.rate_limit;
    charge : Framework_http_internal.Declaration.rate_limit -> Db.quota_identity ->
      (unit,Reply.terminal_denial) result;
  }

  let read_admission ~policy charge =
    let module D = Framework_http_internal.Declaration in
    if policy.D.key <> D.Verified_tenant then Error D.Invalid_declaration
    else Ok {policy;charge}

  let limited_numeric_read admission =
    Framework_http_internal.Declaration.protected_tenant_rate_limited_numeric_get ~limit:admission.policy

  let read_with_admission admission grant binding ~tenant run =
    match read grant binding ~tenant (fun access ->
      match admission.charge admission.policy (Db.quota_identity access) with
      | Ok () -> Result.map Result.ok (run access)
      | Error refusal -> Ok (Error refusal)) with
    | Ok result -> result
    | Error Error.Not_found -> Error Reply.Denied
    | Error _ -> Error Reply.Unavailable

  let change grant binding = run Db.with_change grant binding.data binding.bridge
  let cursor grant binding ~tenant ~policy layout params callback =
    let enter bridge work ~verified_actor ~generation ~credential_revision ~tenant callback =
      Db.with_read bridge work ~verified_actor ~tenant (fun access ->
        Db.cursor access ~policy ~account_generation:generation ~credential_revision layout params callback) in
    run_with_identity enter grant binding.data binding.bridge ~tenant callback
  type relations = {pool:Postgres.pool;reader:Db.relations}
  let bind_relations ~data ~issuer models =
    Result.map (fun reader -> {pool=data;reader}) (Db.bind_relations ~data ~issuer models)
  let relations ~max_queries grant binding =
    run (Db.with_relations ~max_queries) grant binding.pool binding.reader
  type ('s,'t,'v) change_set = {data_pool:Postgres.pool;operation:('s,'t,'v) Db.change_set}
  let bind_change ~data ~issuer operation =
    Result.map (fun operation -> {data_pool=data;operation}) (Db.bind_change ~data ~issuer operation)
  let update grant binding ~tenant ~source ~targets ~expected ~replacement =
    let enter operation work ~verified_actor ~tenant () =
      Db.with_change_set operation work ~verified_actor ~tenant ~source ~targets ~expected ~replacement in
    run enter grant binding.data_pool binding.operation ~tenant ()
  type ('m,'v) versioned = {data_pool:Postgres.pool; tracked:('m,'v) Db.versioned}
  let bind_versioned ~data ~issuer ?hooks model =
    Result.map (fun tracked -> {data_pool=data;tracked}) (Db.bind_versioned ~data ~issuer ?hooks model)
  let versioned_find ?scope grant binding = run (Db.versioned_find ?scope) grant binding.data_pool binding.tracked
  let versioned_find_with_visibility ?scope ~visibility grant binding =
    run (Db.versioned_find_with_visibility ?scope ~visibility) grant binding.data_pool binding.tracked
  let versioned_find_projected ?scope grant binding ~tenant projection key =
    let enter bridge work ~verified_actor ~tenant () =
      Db.versioned_find_projected ?scope bridge work ~verified_actor ~tenant projection key in
    run enter grant binding.data_pool binding.tracked ~tenant ()
  let versioned_restore grant binding = run Db.versioned_restore grant binding.data_pool binding.tracked
  let versioned_force_delete grant binding = run Db.versioned_force_delete grant binding.data_pool binding.tracked
  let versioned_change grant binding = run Db.versioned_change grant binding.data_pool binding.tracked
end
