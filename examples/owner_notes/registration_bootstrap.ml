(* Reviewed local starter wiring. Only the explicit worker opens a sender. *)
open Local_mail_bootstrap
type error = Local_mail_bootstrap.error = Invalid | Unavailable
module S = Account_registration_service

type shared = {key_file:string; from:Framework_mail.mailbox}
type config = {pool:P.runtime P.Config.t; shared:shared}
type 'clock live = {service:S.t; admission:Admission.registration; clock:'clock Eio.Time.Mono.t}

let key_path () = key_path "FRAMEWORK_REGISTRATION_KEY_FILE"
let settings role setting =
  let* () = local () in
  let* uri = required setting in
  let* pool = input (P.Config.local_runtime ~user:role ~uri ()) in
  let* key_file = key_path () in
  let* address = required "FRAMEWORK_REGISTRATION_FROM" in
  let* from = Option.to_result ~none:Invalid (Framework_mail.mailbox address) in
  Ok {pool;shared={key_file;from}}

let listener_config ~accounts =
  let* config = settings "framework_account_registration" "FRAMEWORK_REGISTRATION_DATABASE_URL" in
  if P.Config.same_database config.pool accounts then Ok config else Error Invalid

let key_id = Result.get_ok (C.Key_id.make "generated-local-v1")
let with_listener env config run =
  with_runtime env ~max_waiting:8 @@ fun tokens ->
  with_key Account_registration.Mail.value ~key_id config.shared.key_file tokens @@ fun keys ->
  with_runtime env ~max_waiting:2 @@ fun password_runtime ->
  with_pool env config.pool @@ fun pool ->
  let* admission = fixed (Admission.registration_of_pool pool) in
  let* service = fixed (S.bind ~pool ~token_runtime:tokens ~password_runtime ~keys ~from:config.shared.from) in
  Ok (run {service;admission;clock=Eio.Stdenv.mono_clock env})

let routes live ~with_frame ~current ~select =
  let open Account_registration_browser in
  match live with
  | None -> routes_offline ~with_frame ~current ~select
  | Some {service;admission;clock} -> routes ~service ~admission ~clock ~with_frame ~current ~select

let report = function
  | Error Invalid -> prerr_endline "Invalid local registration configuration."; 2
  | Error Unavailable -> prerr_endline "Local registration operation unavailable."; 5
  | Ok status -> status

let initialize_key () =
  report (let* () = local () in
    let* path = key_path () in
    Eio_main.run @@ fun env ->
    with_runtime env @@ fun runtime ->
    let* key = fixed (C.Encryption.generate_key runtime Account_registration.Mail.value ~id:key_id) in
    Fun.protect ~finally:(fun () -> C.Encryption.destroy_key key) @@ fun () ->
    let* _,seed = fixed (K.Provisioning.encryption_key_to_master runtime key) in
    Fun.protect ~finally:(fun () -> Bytes.fill seed 0 32 '\000') @@ fun () ->
    let* () = write_key path seed in
    print_endline "Registration key created."; Ok 0)

let deliver () =
  report (let* config = settings "framework_registration_worker" "FRAMEWORK_REGISTRATION_WORKER_DATABASE_URL" in
    let* directory,transport = capture ~directory_setting:"FRAMEWORK_REGISTRATION_CAPTURE_DIR"
      ~executable_setting:"FRAMEWORK_REGISTRATION_LOCAL_CAPTURE" in
    Eio_main.run @@ fun env ->
    with_runtime env @@ fun tokens ->
    with_key Account_registration.Mail.value ~key_id config.shared.key_file tokens @@ fun keys ->
    with_pool env config.pool @@ fun pool ->
    let worker = S.worker ~pool ~token_runtime:tokens ~keys ~from:config.shared.from in
    let cwd = Eio.Path.(Eio.Stdenv.fs env / directory) in
    let* result = fixed (Mail_bootstrap.with_sendmail ~process_mgr:(Eio.Stdenv.process_mgr env)
      ~clock:(Eio.Stdenv.clock env) ~cwd transport (S.dispatch_worker worker)) in
    match result with
    | Error (S.Storage_failed Framework_db.Error.Commit_unknown) | Ok S.Indeterminate ->
        prerr_endline "Registration delivery outcome unknown. Inspect current state before another action."; Ok 4
    | Error _ -> Error Unavailable
    | Ok S.Requeued -> prerr_endline "Registration delivery was not started and is queued."; Ok 4
    | Ok S.Unsent -> prerr_endline "Registration delivery was not started."; Ok 4
    | Ok S.Discarded -> print_endline "Registration delivery discarded."; Ok 0
    | Ok S.Idle -> print_endline "No pending registration delivery."; Ok 0
    | Ok S.Handed_off -> print_endline "Registration delivery handed to local capture."; Ok 0)
