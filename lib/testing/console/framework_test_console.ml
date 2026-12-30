module W = Framework_test_wire

type error = Invalid_input | Process | Timeout | Too_large
type assertion = Exit_mismatch | Output_mismatch | Invalid_json | Error_mismatch
type response = {status:Eio.Process.exit_status; stdout:string; stderr:string}
type program = {execute:string -> string list -> response; domain:Domain.id}

let limit = 65_536
let check error condition = if condition then Ok () else Error error

let valid_path executable =
  String.length executable <= 1024 &&
  String.for_all (fun c -> c >= ' ' && c <> '\127') executable &&
  match String.split_on_char '/' executable with
  | "" :: (_ :: _ as parts) -> List.for_all (fun part -> part <> "" && part <> "." && part <> "..") parts
  | _ -> false

let program ~mgr ~clock ~cwd ~executable =
  if not (valid_path executable) then Error Invalid_input else
  let execute stdin args =
    Eio.Time.Timeout.run_exn (Eio.Time.Timeout.seconds clock 5.) (fun () ->
      Eio.Switch.run (fun sw ->
        let out,child_out = Eio.Process.pipe ~sw mgr in
        let err,child_err = Eio.Process.pipe ~sw mgr in
        let child = Eio.Process.spawn ~sw mgr ~cwd ~executable ~env:[||]
          ~stdin:(Eio.Flow.string_source stdin) ~stdout:child_out ~stderr:child_err (executable::args) in
        Eio.Flow.close child_out;
        Eio.Flow.close child_err;
        let stdout,stderr = Eio.Fiber.pair (fun () -> W.read ~limit out) (fun () -> W.read ~limit err) in
        let status = Eio.Process.await child in
        {status;stdout;stderr})) in
  Ok {execute;domain=Domain.self ()}

let run ?(stdin="") program args =
  if program.domain <> Domain.self () || String.length stdin > limit ||
     List.compare_length_with args 32 > 0 ||
     not (List.for_all (fun arg -> String.length arg <= 4096 && not (String.contains arg '\000')) args) ||
     List.fold_left (fun sum arg -> sum + String.length arg) 0 args > 4096
  then Error Invalid_input
  else
    try Ok (program.execute stdin args) with
    | Eio.Time.Timeout -> Error Timeout
    | W.Limit -> Error Too_large
    | Eio.Io _ -> Error Process
    | exn when not (W.must_propagate exn) -> Error Process

let expect_exit response expected = check Exit_mismatch (response.status=`Exited expected)
let expect_stdout response expected = check Output_mismatch (response.stdout=expected)
let expect_stderr response expected = check Output_mismatch (response.stderr=expected)
let expect_json response expected =
  try check Output_mismatch (W.equal_json response.stdout expected) with W.Malformed -> Error Invalid_json
let expect_error response ~operation ~code =
  try
    let body = W.json response.stdout in
    let matches = match body with
      | `Assoc ["error",`Assoc ["code",`String actual;"message",`String _];
                "ok",`Bool false;"operation",`String command;"schema_version",`Int 1] ->
          actual=code && command=operation
      | _ -> false in
    check Error_mismatch matches
  with W.Malformed -> Error Invalid_json
