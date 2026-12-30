open Framework_http_internal
module B = Reply.Browser_output
module Crypto = Framework_crypto
type start_error = Invalid_configuration | Services_unavailable
let ( let* ) = Result.bind

let delivery runtime scope : Account_service.delivery =
  let export narrow token =
    Scope.check_writing scope;
    let result = Framework_crypto_bootstrap.Provisioning.token_to_wire runtime token in
    Scope.check_writing scope;
    let* value = result in
    Option.to_result ~none:Crypto.Error.Invalid_input (narrow value) in
  {session_cookie_value = (fun token -> export B.session_value token);
   csrf_value = (fun token -> export B.csrf_value token)}

let available result = Result.map_error (fun _ -> Services_unavailable) result

(* These resource brackets use their own error types. Preserve the callback's
   start_error across each bracket, including when the listener returns. *)
let ( let@ ) acquire run =
  let* result = available (acquire (fun resource -> Ok (run resource))) in
  result

let token_waiting = 8
let password_waiting = 2

module Budgets = struct
  module Shared = Framework_crypto_bootstrap.Admission
  type t = {tokens : Shared.t; passwords : Shared.t}
  let create () =
    let* tokens = available (Shared.create ~workers:1 ~max_waiting:token_waiting) in
    let* passwords = available (Shared.create ~workers:1 ~max_waiting:password_waiting) in
    Ok {tokens; passwords}
end

let with_pool_passwords budgets ~domain_mgr ~pool ~token_waiters ~password_waiters create run =
  let runtime ~max_waiting select fn = match budgets with
    | None -> Framework_crypto_bootstrap.with_runtime ~domain_mgr ~workers:1 ~max_waiting fn
    | Some budgets -> Framework_crypto_bootstrap.with_shared_runtime ~domain_mgr
        ~admission:(select budgets) ~workers:1 ~max_waiting fn in
  let@ token_runtime = runtime ~max_waiting:token_waiters (fun b -> b.Budgets.tokens) in
  let@ password_runtime = runtime ~max_waiting:password_waiters (fun b -> b.Budgets.passwords) in
  let* dummy_input = available (Crypto.Password.input "framework account dummy verification") in
  let* admission = available (Admission.of_pool pool) in
  let* server = create ~pool ~admission ~token_runtime ~password_runtime ~dummy_input in
  run (Account_browser.make_live server (delivery token_runtime))

let with_passwords budgets ~stdenv ~domain_mgr ~config create run =
  let@ pool = Framework_db.Postgres.with_pool ~stdenv config in
  with_pool_passwords budgets ~domain_mgr ~pool ~token_waiters:8 ~password_waiters:2 create run

let rehash_role = "framework_account_rehash"
let recent_role = "framework_account_recent"

let validate_primary config =
  let uses_login user = Framework_db.Postgres.Config.uses_login ~user config in
  if uses_login rehash_role || uses_login recent_role then Error Invalid_configuration else Ok ()

let create_current ~pool ~admission ~token_runtime ~password_runtime ~dummy_input =
  let* dummy = available (Crypto.Password.hash password_runtime dummy_input) in
  available (Account_service.create ~pool ~admission ~token_runtime ~password_runtime ~dummy)

let with_current budgets ~stdenv ~domain_mgr ~config run =
  let* () = validate_primary config in
  with_passwords budgets ~stdenv ~domain_mgr ~config create_current run

module Paired = struct
  module Pg = Framework_db.Postgres

  type config = {db : Pg.runtime Pg.Config.t; token_waiters : int; password_waiters : int}
  type slot = {db_slot : Pg.Domain_pools.slot; token_waiters : int; password_waiters : int}

  (* test/account_domain_pools checks this against the pinned native profile. *)
  let current_password_kib = 65536

  let config ~uri ~db_connections ~db_waiters ~token_workers ~token_waiters
      ~password_workers ~password_waiters ~argon2_memory_kib
      ?checkout_timeout ?statement_timeout_ms ?lock_timeout_ms () =
    if db_connections < 2 || token_workers <> 2 || password_workers <> 2 ||
       token_waiters < 0 || token_waiters > 16 || password_waiters < 0 || password_waiters > 4 ||
       argon2_memory_kib < password_workers * current_password_kib
    then Error Invalid_configuration else
    let* db = Pg.Config.runtime ~uri ~max_connections:db_connections ~max_waiting:db_waiters
        ?checkout_timeout ?statement_timeout_ms ?lock_timeout_ms ()
      |> Result.map_error (fun _ -> Invalid_configuration) in
    let* () = validate_primary db in
    Ok {db;token_waiters;password_waiters}

  let prepare ~stdenv (config : config) =
    let* first,second = available (Pg.Domain_pools.prepare ~stdenv config.db) in
    let tokens_for_second = config.token_waiters / 2 in
    let passwords_for_second = config.password_waiters / 2 in
    Ok ({db_slot=first;token_waiters=config.token_waiters - tokens_for_second;
         password_waiters=config.password_waiters - passwords_for_second},
        {db_slot=second;token_waiters=tokens_for_second;password_waiters=passwords_for_second})

  let with_live ~stdenv ~domain_mgr slot run =
    let@ pool = Pg.Domain_pools.with_pool ~stdenv slot.db_slot in
    with_pool_passwords None ~domain_mgr ~pool ~token_waiters:slot.token_waiters
      ~password_waiters:slot.password_waiters create_current run
end

let with_mixed budgets ~stdenv ~domain_mgr ~config ~promote run =
  with_passwords budgets ~stdenv ~domain_mgr ~config (fun ~pool ~admission ~token_runtime ~password_runtime ~dummy_input ->
    available (Account_service.create_mixed ~pool ~admission ~token_runtime ~password_runtime ~dummy_input ~promote)) run

let with_reader budgets ~stdenv ~domain_mgr ~config run =
  let* () = validate_primary config in
  with_mixed budgets ~stdenv ~domain_mgr ~config ~promote:false run

type rehash_config = Framework_db.Postgres.runtime Framework_db.Postgres.Config.t

let rehash_config ~primary ~uri =
  let* () = validate_primary primary in
  Framework_db.Postgres.Config.local_runtime_like ~primary ~user:rehash_role ~uri ()
  |> Result.map_error (fun _ -> Invalid_configuration)

let with_promotion budgets ~stdenv ~domain_mgr ~config run =
  with_mixed budgets ~stdenv ~domain_mgr ~config ~promote:true run


type recent_config = Framework_db.Postgres.runtime Framework_db.Postgres.Config.t

let recent_config ~primary ~uri =
  let* () = validate_primary primary in
  Framework_db.Postgres.Config.local_runtime_like ~primary ~user:recent_role ~uri ()
  |> Result.map_error (fun _ -> Invalid_configuration)

let with_recent budgets ~stdenv ~domain_mgr ~config ~mixed ~purposes run =
  with_passwords budgets ~stdenv ~domain_mgr ~config (fun ~pool ~admission ~token_runtime ~password_runtime ~dummy_input ->
    let* server =
      if mixed then available (Account_service.create_mixed ~pool ~admission ~token_runtime
        ~password_runtime ~dummy_input ~promote:false)
      else create_current ~pool ~admission ~token_runtime ~password_runtime ~dummy_input in
    available (Account_service.enable_recent ~purposes server)) run

let partition ~parts config =
  Framework_db.Postgres.Config.partition_runtime ~parts config
  |> Result.map_error (fun _ -> Invalid_configuration)

let partition_primary ~parts config =
  let* () = validate_primary config in
  partition ~parts config

let partition_rehash = partition
let partition_recent = partition

let with_live ~stdenv = with_current None ~stdenv
let with_mixed_passwords ~stdenv = with_reader None ~stdenv
let with_rehash ~stdenv = with_promotion None ~stdenv
let with_recent_password ~stdenv = with_recent None ~stdenv

let with_shared_live ~budgets = with_current (Some budgets)
let with_shared_mixed_passwords ~budgets = with_reader (Some budgets)
let with_shared_rehash ~budgets = with_promotion (Some budgets)
let with_shared_recent_password ~budgets = with_recent (Some budgets)
