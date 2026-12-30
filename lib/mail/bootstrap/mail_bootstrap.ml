module C = Mail_capability

type config = { executable : string; timeout_seconds : float }
type error = Invalid_config | Disabled

let config ~executable ~timeout_seconds =
  let valid_path =
    String.length executable <= 1024 && String.is_valid_utf_8 executable &&
    String.for_all (fun c -> c >= ' ' && c <> '\127') executable &&
    match String.split_on_char '/' executable with
    | "" :: (_ :: _ as parts) ->
        List.for_all (fun part -> part <> "" && part <> "." && part <> "..") parts
    | _ -> false in
  if valid_path && Float.is_finite timeout_seconds &&
     timeout_seconds >= 0.05 && timeout_seconds <= 10.0
  then Ok {executable; timeout_seconds}
  else Error Invalid_config

exception Too_much_output

let diagnostic_limit = 8192
let child_environment = [|"LANG=C";"LC_ALL=C";"TZ=UTC"|]

let drain flow =
  let scratch = Cstruct.create 1024 in
  let rec read remaining =
    match Eio.Flow.single_read flow scratch with
    | exception End_of_file -> ()
    | count when count > remaining -> raise Too_much_output
    | count -> read (remaining - count) in
  read diagnostic_limit

let send ~process_mgr ~clock ~cwd config message =
  let started = ref false in
  try
    Eio.Time.with_timeout_exn clock config.timeout_seconds @@ fun () ->
    Eio.Switch.run @@ fun sw ->
    let child_input, input = Eio.Process.pipe ~sw process_mgr in
    let output, child_output = Eio.Process.pipe ~sw process_mgr in
    let process = Eio.Process.spawn ~sw process_mgr ~cwd ~stdin:child_input
      ~stdout:child_output ~stderr:child_output ~env:child_environment
      ~executable:config.executable [config.executable; "-oi"; "-t"] in
    started := true;
    Eio.Flow.close child_input;
    Eio.Flow.close child_output;
    let supply () =
      Fun.protect ~finally:(fun () -> Eio.Flow.close input)
        (fun () -> Eio.Flow.copy_string (C.wire message) input) in
    Eio.Fiber.both supply (fun () -> drain output);
    (* On cancellation Eio's switch release owns the kill and reap. Its
       process waiter may already be canceled, so do not await it here. *)
    match Eio.Process.await process with
    | `Exited 0 -> Ok ()
    | `Exited _ | `Signaled _ -> Error C.Outcome_unknown
  with
  | Eio.Time.Timeout | Too_much_output ->
      if !started then Error C.Outcome_unknown else Error C.Unavailable
  | Eio.Io _ -> if !started then Error C.Outcome_unknown else Error C.Unavailable

let with_sendmail ~process_mgr ~clock ~cwd config run =
  match Sys.getenv_opt "FRAMEWORK_ENV" with
  | Some ("development" | "test") ->
      let current_fiber () = Effect.perform Eio.Private.Effects.Get_context in
      let owner = current_fiber () and domain = Domain.self () and live = ref true in
      let sender = C.issue (fun message ->
        if Domain.self () <> domain || not !live || current_fiber () != owner then Error C.Closed
        else send ~process_mgr ~clock ~cwd config message) in
      Ok (Fun.protect ~finally:(fun () -> live := false) (fun () -> run sender))
  | _ -> Error Disabled
