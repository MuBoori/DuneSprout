(* Reviewed local provisioning. File descriptor 0 carries exact password bytes. *)
open Framework_db

let invalid_input () = prerr_endline "Invalid local account setup input"; 2
let unavailable () = prerr_endline "Account setup unavailable"; 5

let uncertain () =
  prerr_endline "Account setup outcome unknown. Use a fresh authorized connection to inspect current account state before deciding whether to provision again.";
  4

let password_from_fd () =
  let buffer = Bytes.create 1025 in
  let rec read offset =
    if offset = Bytes.length buffer then Error Framework_crypto.Error.Invalid_input
    else
      let count = Unix.read Unix.stdin buffer offset (Bytes.length buffer - offset) in
      if count = 0 then Framework_crypto.Password.input (Bytes.sub_string buffer 0 offset)
      else read (offset + count)
  in
  Fun.protect ~finally:(fun () -> Bytes.fill buffer 0 (Bytes.length buffer) '\000')
    (fun () ->
      if Unix.isatty Unix.stdin then Error Framework_crypto.Error.Invalid_input
      else read 0)

let provision ~uri ~email input =
  match Postgres.Config.local_runtime ~user:"framework_account_setup" ~uri () with
  | Error _ -> unavailable ()
  | Ok config ->
      let result = Eio_main.run (fun env ->
        let domain_mgr = Eio.Stdenv.domain_mgr env in
        Framework_crypto_bootstrap.with_runtime ~domain_mgr ~workers:1 ~max_waiting:0
          (fun runtime -> Framework_crypto.Password.hash runtime input)
        |> Result.map (fun password ->
          Postgres.with_pool ~stdenv:(env :> Caqti_eio.stdenv) config (fun pool ->
            Account_credentials.Provisioning.insert pool ~email ~password)))
      in
      match result with
      | Ok (Ok _) -> print_endline "Provisioned account"; 0
      | Ok (Error Error.Conflict) -> prerr_endline "Account already exists"; 4
      | Ok (Error Error.Commit_unknown) -> uncertain ()
      | Ok (Error _) | Error _ -> unavailable ()

let run address =
  let setup () =
    match Sys.getenv_opt "FRAMEWORK_ENV", Sys.getenv_opt "FRAMEWORK_ACCOUNT_SETUP_DATABASE_URL" with
    | Some ("development" | "test"), Some uri ->
        (match Account_model.Email.of_string address with
        | None -> invalid_input ()
        | Some email ->
            match password_from_fd () with
            | Ok input -> provision ~uri ~email input
            | Error _ -> invalid_input ())
    | _ -> invalid_input () in
  try setup () with Unix.Unix_error _ | Eio.Io _ -> unavailable ()
