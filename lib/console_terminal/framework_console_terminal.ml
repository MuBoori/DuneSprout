external reopen_tty : Unix.file_descr -> Unix.file_descr option = "framework_console_reopen_tty"

let same_device a b =
  a.Unix.st_kind = Unix.S_CHR && b.Unix.st_kind = Unix.S_CHR &&
  a.st_dev = b.st_dev && a.st_ino = b.st_ino && a.st_rdev = b.st_rdev

let read_line fd ~limit =
  let input = Bytes.create 1 and buffer = Buffer.create limit in
  let rec next bytes =
    Eio.Fiber.check ();
    match Unix.read fd input 0 1 with
    | 0 -> Error `End_of_input
    | _ ->
        let byte = Bytes.get input 0 in
        if byte = '\n' then Ok (Buffer.contents buffer)
        else if bytes = limit then Error `Limit
        else (Buffer.add_char buffer byte; next (bytes + 1))
    | exception Unix.Unix_error ((Unix.EAGAIN | Unix.EWOULDBLOCK), _, _) ->
        Eio_unix.await_readable fd;
        next bytes
    | exception Unix.Unix_error (Unix.EINTR, _, _) -> next bytes
    | exception Unix.Unix_error _ -> Error `Input_failed in
  next 0

let ask ~emit ~limit =
  try
    Eio.Fiber.check ();
    if not (Unix.isatty Unix.stdin && Unix.isatty Unix.stderr) then Error `Unavailable else
    let source = Unix.dup ~cloexec:true Unix.stdin in
    Fun.protect ~finally:(fun () -> Unix.close source) (fun () ->
      let input = Unix.fstat source in
      let matching_output () =
        Unix.isatty source && Unix.isatty Unix.stderr &&
        same_device input (Unix.fstat Unix.stdin) && same_device input (Unix.fstat Unix.stderr) in
      if not (matching_output ()) then Error `Unavailable else
      match reopen_tty source with
      | None -> Error `Unavailable
      | Some fd ->
          Fun.protect ~finally:(fun () -> Unix.close fd) (fun () ->
            if not (Unix.isatty fd && same_device input (Unix.fstat fd) && matching_output ()) then
              Error `Unavailable
            else if emit () then read_line fd ~limit else Error `Output_failed))
  with Unix.Unix_error _ -> Error `Unavailable

let attach terminal = Framework_console.Prompt_adapter.attach ~ask terminal
