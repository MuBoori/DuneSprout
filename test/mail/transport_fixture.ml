module M = Framework_mail
module B = Mail_bootstrap

let () =
  let executable, directory = Sys.argv.(1), Sys.argv.(2) in
  let address value = Option.get (M.mailbox value) in
  let required = Result.get_ok in
  assert (B.config ~executable:"sendmail" ~timeout_seconds:1.0 = Error B.Invalid_config);
  assert (B.config ~executable:"/tmp/../sendmail" ~timeout_seconds:1.0 = Error B.Invalid_config);
  assert (B.config ~executable ~timeout_seconds:nan = Error B.Invalid_config);
  let timeout_seconds = float_of_string Sys.argv.(3) in
  let config = required (B.config ~executable ~timeout_seconds) in
  let message = required (M.compose ~from:(address "sender@example.test")
    ~to_:[address "capture@example.test"] ~date:(Option.get (M.date ~unix_seconds:1700000000L))
    ~subject:(Option.get (M.subject "Fixture café")) ~text:(String.make 65000 'x')
    ~attachments:[Option.get (M.attachment ~name:"payload.bin" ~kind:M.Binary (String.make 130000 '\000'))] ()) in
  Eio_main.run @@ fun env ->
  let cwd = Eio.Path.(Eio.Stdenv.fs env / directory) in
  let clock = Eio.Stdenv.clock env in
  let run () =
    let outcome = B.with_sendmail ~process_mgr:(Eio.Stdenv.process_mgr env) ~clock
      ~cwd config (fun sender ->
        let child = Eio.Switch.run (fun sw ->
          Eio.Fiber.fork_promise ~sw (fun () -> M.send sender message) |> Eio.Promise.await_exn) in
        assert (child = Error M.Closed);
        sender, M.send sender message) in
    match outcome with
    | Error B.Disabled -> print_endline "disabled"
    | Error B.Invalid_config -> failwith "checked config refused"
    | Ok (sender,result) ->
        assert (M.send sender message = Error M.Closed);
        print_endline (match result with
          | Ok () -> "accepted"
          | Error M.Outcome_unknown -> "unknown"
          | Error M.Unavailable -> "unavailable"
          | Error (M.Closed | M.Full) -> "unexpected") in
  if Array.length Sys.argv = 4 then run ()
  else match Eio.Cancel.sub (fun cancel ->
    Eio.Switch.run (fun sw ->
      Eio.Fiber.fork_daemon ~sw (fun () ->
        let marker = Eio.Path.(cwd / "child.pid") in
        let rec wait () =
          if not (Eio.Path.is_file marker) then (Eio.Time.sleep clock 0.005; wait ()) in
        wait ();
        Eio.Cancel.cancel cancel Exit;
        `Stop_daemon);
      run ())) with
  | exception Eio.Cancel.Cancelled Exit -> print_endline "cancelled"
  | () -> failwith "send translated external cancellation"
