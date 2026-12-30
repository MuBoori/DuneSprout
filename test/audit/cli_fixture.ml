(* Test-only executable: two audited write commands behind the demo gate and
   fatal boundary. [fixture:wait] prints a fixed line after the intent is
   recorded and its signal handlers are installed, then waits for one stdin line or a signal. [fixture:raise] lets an
   exception escape. Neither prints the exception or any input. [fixture:read]
   is a read-class command that passes the shared ungranted read gate
   ([Framework_audit_command.gate_read], which generated applications and
   framework-scheduler use) and prints a fixed line when its body runs. *)
open Cmdliner
module Command = Demo_cli.Cli_command
module Console = Framework_console_eio

let wait () =
  Eio_main.run @@ fun env ->
  let grace = match Console.grace ~seconds:0.5 with Ok grace -> grace | Error `Invalid_grace -> exit 2 in
  let result = Console.run ~clock:(Eio.Stdenv.mono_clock env) ~grace (fun ~sw:_ ~stop ->
    (* Printed once the signal handlers are installed. *)
    print_endline "ready";
    Eio.Fiber.first
      (fun () -> match Eio.Promise.await stop with Console.Interrupt -> 130 | Terminate -> 143)
      (fun () ->
        let input = Eio.Buf_read.of_flow ~max_size:64 (Eio.Stdenv.stdin env) in
        ignore (Eio.Buf_read.line input); 0)) in
  match result with
  | Ok status -> status
  | Error (Console.Interrupted Interrupt) -> 130
  | Error (Console.Interrupted Terminate) -> 143
  | Error (Console.Busy | Console.Failed) -> 5

let raise_ () = failwith (Option.value ~default:"fixture" (Sys.getenv_opt "AUDIT_SENTINEL_MESSAGE"))

let () =
  let json = Arg.(value & flag & info ["json"]) in
  let flags = Command.flags ~force:"" ~pretend:"" in
  let command name body =
    Command.make_write ~name ~doc:"Fixture." ~flags ~json ~scope:Forced
      Term.(const (fun _ ~force:_ ~pretend:_ -> body ()) $ json) in
  let read = Command.make_read ~name:"fixture:read" ~doc:"Fixture." ~json ~scope:Plain_read
      Term.(const (fun _ () -> print_endline "read ran"; 0) $ json) in
  let gate : Command.gate = fun context ~name ~json admission run ->
    match admission with
    | Command.Read ->
        Framework_audit_command.gate_read ~operation:name ~refuse:(Demo_cli.Audit_runtime.refuse ~json name) run
    | Command.Run _ | Command.Refuse_production _ | Command.Invalid_environment ->
        Demo_cli.Audit_runtime.gate context ~name ~json admission run in
  let registry = match command "fixture:wait" wait, command "fixture:raise" raise_, read with
    | Ok first, Ok second, Ok third -> Command.group ~gate ~name:"framework-demo"
                                         ~version:"0.1.0-dev" [first; second; third]
    | Error e, _, _ | _, Error e, _ | _, _, Error e -> Error e in
  match registry with
  | Ok command -> exit (Demo_cli.Audit_runtime.eval command)
  | Error Command.Invalid_command_registry -> prerr_endline "invalid_command_registry"; exit 2
