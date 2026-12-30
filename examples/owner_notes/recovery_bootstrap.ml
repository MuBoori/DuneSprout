(* Only the explicitly invoked worker has a mail transport. *)
open Local_mail_bootstrap
type error = Local_mail_bootstrap.error = Invalid | Unavailable
module S = Account_recovery_delivery
let purpose = Account_recovery.Outbox.Purpose.value
let key_id = Result.get_ok (C.Key_id.make "generated-recovery-v1")
let key_path () = key_path "FRAMEWORK_RECOVERY_KEY_FILE"

type config = {pool:P.runtime P.Config.t; key_file:string}
type 'clock live = {service:S.producer; admission:Admission.recovery; clock:'clock Eio.Time.Mono.t}

let settings ~role ~setting =
  let* () = local () in
  let* uri = required setting in
  let* pool = input (P.Config.local_runtime ~user:role ~uri ()) in
  let* key_file = key_path () in
  Ok {pool;key_file}

let listener_config ~accounts =
  let* config = settings ~role:"framework_account_recovery" ~setting:"FRAMEWORK_RECOVERY_DATABASE_URL" in
  if P.Config.same_database config.pool accounts then Ok config else Error Invalid

let with_listener env config run =
  with_runtime env ~max_waiting:8 @@ fun tokens ->
  with_key purpose ~key_id config.key_file tokens @@ fun keys ->
  with_runtime env ~max_waiting:2 @@ fun password_runtime ->
  with_pool env config.pool @@ fun pool ->
  let* admission = fixed (Admission.recovery_of_pool pool) in
  let* service = fixed (S.producer ~pool ~token_runtime:tokens ~password_runtime ~keys) in
  Ok (run {service;admission;clock=Eio.Stdenv.mono_clock env})

let routes live ~with_frame ~current ~select =
  let open Account_recovery_browser in
  match live with
  | None -> routes_offline ~with_frame ~current ~select
  | Some {service;admission;clock} -> producer_routes ~service ~admission ~clock ~with_frame ~current ~select

let report = function
  | Error Invalid -> prerr_endline "Invalid local recovery configuration."; 2
  | Error Unavailable -> prerr_endline "Local recovery operation unavailable."; 5
  | Ok status -> status

let initialize_key () =
  report (let* () = local () in
    let* path = key_path () in
    Eio_main.run @@ fun env ->
    with_runtime env @@ fun runtime ->
    let* key = fixed (C.Encryption.generate_key runtime purpose ~id:key_id) in
    Fun.protect ~finally:(fun () -> C.Encryption.destroy_key key) @@ fun () ->
    let* _,seed = fixed (K.Provisioning.encryption_key_to_master runtime key) in
    Fun.protect ~finally:(fun () -> Bytes.fill seed 0 32 '\000') @@ fun () ->
    let* () = write_key path seed in
    print_endline "Recovery key created."; Ok 0)

let deliver () =
  report (let* config = settings ~role:"framework_recovery_worker" ~setting:"FRAMEWORK_RECOVERY_WORKER_DATABASE_URL" in
    let* address = required "FRAMEWORK_RECOVERY_FROM" in
    let* from = Option.to_result ~none:Invalid (Framework_mail.mailbox address) in
    let* directory,transport = capture ~directory_setting:"FRAMEWORK_RECOVERY_CAPTURE_DIR"
      ~executable_setting:"FRAMEWORK_RECOVERY_LOCAL_CAPTURE" in
    Eio_main.run @@ fun env ->
    with_runtime env @@ fun tokens ->
    with_key purpose ~key_id config.key_file tokens @@ fun keys ->
    with_pool env config.pool @@ fun pool ->
    let worker = S.worker ~pool ~token_runtime:tokens ~keys ~from in
    let cwd = Eio.Path.(Eio.Stdenv.fs env / directory) in
    let* result = fixed (Mail_bootstrap.with_sendmail ~process_mgr:(Eio.Stdenv.process_mgr env)
      ~clock:(Eio.Stdenv.clock env) ~cwd transport (S.dispatch_worker worker)) in
    match result with
    | Error (S.Storage_failed Framework_db.Error.Commit_unknown) | Ok S.Indeterminate ->
        prerr_endline "Recovery delivery outcome unknown. Inspect current state before another action."; Ok 4
    | Error _ -> Error Unavailable
    | Ok S.Requeued -> prerr_endline "Recovery delivery was not started and is queued."; Ok 4
    | Ok S.Unsent -> prerr_endline "Recovery delivery was not started."; Ok 4
    | Ok S.Discarded -> print_endline "Recovery delivery discarded."; Ok 0
    | Ok S.Idle -> print_endline "No pending recovery delivery."; Ok 0
    | Ok S.Handed_off -> print_endline "Recovery delivery handed to local capture."; Ok 0)
