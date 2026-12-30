module Pg = Framework_db.Postgres
module Crypto = Framework_crypto
module Service = Account_registration_service
let ok = Result.get_ok
let ( let* ) = Result.bind

let () = Eio_main.run @@ fun env ->
  let stdenv = (env :> Caqti_eio.stdenv) and domain_mgr = Eio.Stdenv.domain_mgr env in
  let local user name = ok (Pg.Config.local_runtime ~user ~uri:(Sys.getenv name) ()) in
  let login = local "framework_account" "FRAMEWORK_TEST_ACCOUNT_URI" in
  let registration = local "framework_account_registration" "FRAMEWORK_TEST_REGISTRATION_URI" in
  let runtime = Framework_crypto_bootstrap.with_runtime ~domain_mgr ~workers:1 ~max_waiting:2 in
  let bootstrap () =
    ok (runtime @@ fun tokens ->
    runtime @@ fun passwords ->
    let* key_id = Crypto.Key_id.make "browser-fixture" in
    let* key = Crypto.Encryption.generate_key tokens Account_registration.Mail.value ~id:key_id in
    Fun.protect ~finally:(fun () -> Crypto.Encryption.destroy_key key) @@ fun () ->
    let* keys = Crypto.Encryption.keyring ~current:key ~previous:[] in
    ok (Pg.with_pool ~stdenv registration (fun pool ->
      let admission = ok (Admission.registration_of_pool pool) in
      let from = Option.get (Framework_mail.mailbox "fixture-registration@example.test") in
      let service = ok (Service.bind ~pool ~token_runtime:tokens ~password_runtime:passwords ~keys ~from) in
      ok (Account_bootstrap.with_live ~stdenv ~domain_mgr ~config:login (fun live ->
        let select () response = response in
        let routes = ok (Account_browser.routes_with ~live:(Some live) ~select
          ~extend:(Account_registration_browser.routes ~service ~admission ~select ~clock:(Eio.Stdenv.mono_clock env))) in
        let app = ok (Framework_http.Http.create routes) in
        if Sys.argv.(1) = "routes" then (
          ignore (Demo_cli.Cli_output.routes ~json:true (Ok app)); Ok ())
        else
          Eio.Switch.run @@ fun sw ->
          Eio.Fiber.fork_daemon ~sw (fun () ->
            let reader = Eio.Buf_read.of_flow (Eio.Stdenv.stdin env) ~max_size:128 in
            let rec loop () =
              match Eio.Buf_read.line reader with
              | exception End_of_file -> `Stop_daemon
              | "dispatch" ->
                  let disposition, captured = ok (Mail_testing.with_capture ~capacity:1
                    (fun sender -> Service.dispatch_one service sender)) in
                  (match disposition,captured with
                   | Ok Service.Idle, [] -> print_endline "EMPTY"
                   | Ok Service.Handed_off, [mime] ->
                       (* Dedicated private pipe of this owned fixture only. *)
                       Printf.printf "CAPTURE %s\n%!" (Base64.encode_exn mime)
                   | _ -> failwith "unexpected registration dispatch");
                  loop ()
              | _ -> failwith "unknown fixture command" in
            loop ());
          ignore (ok (Framework_http_bootstrap.run ~sw ~net:(Eio.Stdenv.net env)
            ~clock:(Eio.Stdenv.mono_clock env) ~port:0
            ~on_listening:(fun port -> Printf.printf "LISTENING 127.0.0.1:%d\n%!" port) app));
          Ok ()));
    Ok ()));
    Ok ()) in
  if Sys.getenv_opt "FRAMEWORK_ENV" <> Some "test" then invalid_arg "owned registration fixture only";
  bootstrap ()
