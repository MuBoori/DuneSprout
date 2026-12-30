module A = Account_bootstrap
module PA = A.Paired
module H = Framework_http.Http
module B = Framework_http_bootstrap
module M = B.Multicore

let get = function Ok value -> value | Error _ -> failwith "paired account fixture failed"

let config ?(db_connections=2) ?(db_waiters=0) ?(token_workers=2) ?(token_waiters=5)
    ?(password_workers=2) ?(password_waiters=1) ?(argon2_memory_kib=131072) uri =
  PA.config ~uri ~db_connections ~db_waiters ~token_workers ~token_waiters
    ~password_workers ~password_waiters ~argon2_memory_kib ~statement_timeout_ms:10000
    ~lock_timeout_ms:8000 ()

let () = Eio_main.run @@ fun env ->
  let uri = Sys.getenv "FRAMEWORK_TEST_PAIRED_URI" in
  let mode = Sys.argv.(1) in
  let stdenv = (env :> Caqti_eio.stdenv) in
  let refuse reason = Printf.printf "REFUSED %s\n%!" reason in
  if mode = "budget" then (
    List.iter (fun value -> assert (value = Error A.Invalid_configuration))
      [config ~db_connections:1 uri; config ~db_waiters:(-1) uri;
       config ~token_workers:1 uri; config ~token_waiters:17 uri;
       config ~password_workers:1 uri; config ~password_waiters:5 uri;
       config ~argon2_memory_kib:131071 uri];
    assert (Result.is_ok (config uri));
    print_endline "BUDGET")
  else match config uri with
  | Error A.Invalid_configuration -> refuse "configuration"
  | Error A.Services_unavailable -> failwith "unexpected configuration effects"
  | Ok config ->
      match PA.prepare ~stdenv config with
      | Error A.Invalid_configuration -> refuse "configuration"
      | Error A.Services_unavailable -> refuse "unavailable"
      | Ok (first, second) ->
          let stop, seal = Eio.Promise.create () in
          let first_ready, ready = Eio.Promise.create () in
          let listener = get (B.validate ~clock:env#mono_clock ~port:0 ~max_connections:8
            ~request_timeout:12. ()) in
          let with_app context serve =
            let slot = match M.worker context with First -> first | Second -> second in
            match M.worker context, mode with
            | Second, "fail_second" -> Eio.Promise.await first_ready; Error ()
            | _ ->
                PA.with_live ~stdenv:(M.stdenv context) ~domain_mgr:(M.domain_manager context) slot
                  (fun live ->
                    let routes = get (Account_browser.routes ~live:(Some live) ~select:(fun () response -> response)) in
                    let app = get (H.create routes) in
                    (match M.worker context, mode with
                     | First, "fail_second" -> print_endline "FIRST_READY"; Eio.Promise.resolve ready ()
                     | _ -> ());
                    serve (M.application app);
                    Ok ()) |> Result.map_error (fun _ -> ()) in
          let run () = M.run ~env ~stop listener ~with_app ~on_listening:(fun port ->
            Printf.printf "READY %d\n%!" port) in
          if mode = "fail_second" || mode = "fail_startup" then (
            assert (run () = Error M.Application_unavailable);
            if mode = "fail_second" then
              assert (PA.with_live ~stdenv ~domain_mgr:env#domain_mgr first
                (fun _ -> failwith "failed listener reused its consumed account slot") = Error A.Services_unavailable);
            refuse "factory")
          else (
            let command () =
              let input = Eio.Buf_read.of_flow ~max_size:32 env#stdin in
              if Eio.Buf_read.line input <> "stop" then failwith "unexpected fixture command";
              Eio.Promise.resolve seal () in
            Eio.Fiber.both command (fun () -> get (run ())))
