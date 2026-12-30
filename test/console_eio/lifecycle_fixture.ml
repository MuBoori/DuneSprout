(* Test-only composition owns the fixed fixture executable and process manager. *)
module C = Framework_console
module R = Framework_console_eio
let get = function Ok value -> value | Error _ -> failwith "invalid fixture definition"

let work context action =
  Eio_main.run @@ fun env ->
  let clock = Eio.Stdenv.mono_clock env in
  let grace = get (R.grace ~seconds:0.2) in
  R.run ~clock ~grace (fun ~sw ~stop ->
    match action with
    | `Normal -> ()
    | (`Graceful | `Force | `Cleanup_failure | `Child_failure) as action ->
        let executable = Sys.getenv "FRAMEWORK_CONSOLE_FIXTURE_CHILD" in
        let mgr = Eio.Stdenv.process_mgr env in
        Eio.Switch.on_release sw (fun () -> C.diagnostic context "runner release\n");
        let read_end, child_stdout = Eio.Process.pipe ~sw mgr in
        let argv = if action = `Child_failure then [executable; "fail"] else [executable] in
        let child = Eio.Process.spawn ~sw mgr ~executable ~env:[||] ~stdin:Eio.Flow.null
            ~stdout:child_stdout ~stderr:Eio.Flow.null argv in
        Eio.Flow.close child_stdout;
        if action = `Child_failure then (
          assert (Eio.Process.await child = `Exited 7);
          failwith "PRIVATE-CHILD-DIAGNOSTIC");
        let reader = Eio.Buf_read.of_flow ~max_size:32 read_end in
        assert (Eio.Buf_read.line reader = "ready");
        C.diagnostic context (Printf.sprintf "ready %d\n" (Eio.Process.pid child));
        match action with
        | `Graceful ->
            ignore (Eio.Promise.await stop);
            C.diagnostic context "graceful\n"
        | `Cleanup_failure ->
            Eio.Switch.on_release sw (fun () -> failwith "PRIVATE-CLEANUP-DIAGNOSTIC");
            Eio.Fiber.await_cancel ()
        | `Force ->
            (try Eio.Fiber.await_cancel () with
             | (Eio.Cancel.Cancelled _ as exn) ->
                 C.diagnostic context "cancelled\n"; raise exn)
        | `Child_failure -> assert false)

let term =
  let open Cmdliner in
  let actions = Arg.enum ["normal",`Normal; "graceful",`Graceful; "force",`Force;
    "cleanup-failure",`Cleanup_failure; "child-failure",`Child_failure] in
  let action = Arg.(required & opt (some actions) None & info ["action"] ~docv:"ACTION") in
  let json = Arg.(value & flag & info ["json"]) in
  let args = Term.(const (fun action json -> action,json) $ action $ json) in
  let stream channel message = output_string channel message; flush channel; Ok () in
  let terminal = C.streams ~stdout:(stream stdout) ~stderr:(stream stderr) () in
  let hooks = C.scope ~acquire:(fun _ -> Ok ())
    ~release:(fun context () -> C.diagnostic context "console release\n") in
  C.deferred_term ~propagate:R.is_shutdown ~command:(get (C.command_name "fixture:lifecycle"))
    ~terminal ~hooks ~mode:(fun (_,json) -> if json then C.Json else C.Text)
    ~input:(fun _ -> C.No_input) args (fun context (action,_) () ->
      match work context action with
      | Ok () -> Ok (C.success ~text:"done" (`String "done"))
      | Error (R.Interrupted R.Interrupt) -> Error (C.interrupted `Interrupt)
      | Error (R.Interrupted R.Terminate) -> Error (C.interrupted `Terminate)
      | Error R.Busy -> Error (get (C.failure ~status:5 ~code:"signal_scope_busy" ~message:"Signal scope busy"))
      | Error R.Failed -> Error (get (C.failure ~status:5 ~code:"lifecycle_failed" ~message:"Lifecycle failed")))
