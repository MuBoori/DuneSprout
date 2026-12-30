type 'p t = { secret : Native.secret; purpose : 'p Purpose.t }
type 'p digest = string

let ( let* ) = Result.bind
let keep result = match result with Some value -> Ok value | None -> Error Error.Crypto_failure

let valid_base64url = function
  | 'A'..'Z' | 'a'..'z' | '0'..'9' | '-' | '_' -> true
  | _ -> false

let valid_wire wire =
  String.length wire = 43
  && String.for_all valid_base64url wire
  && String.contains "AEIMQUYcgkosw048" wire.[42]

let run runtime operation ~dispose =
  let* result = Worker.run (Runtime.worker runtime) operation ~dispose in
  keep result

let own_result make_token = function
  | None -> Error Error.Crypto_failure
  | Some secret ->
    match make_token secret with
    | token -> token
    | exception ex -> Native.destroy_secret secret; raise ex

let make runtime purpose operation =
  let context = Runtime.context runtime in
  let make_token secret = Ok { secret; purpose } in
  let build_handle () = own_result make_token (operation context) in
  let dispose = function
    | Ok token -> Native.destroy_secret token.secret
    | Error _ -> ()
  in
  Worker.run (Runtime.worker runtime) build_handle ~dispose |> Result.join

let create runtime purpose =
  make runtime purpose Native.token_create

let parse runtime purpose wire =
  let* () = Runtime.check runtime in
  if valid_wire wire then make runtime purpose (fun context -> Native.token_parse context wire)
  else Error Error.Invalid_input

let with_secret runtime token operation =
  let* () = Runtime.check runtime in
  let context = Runtime.context runtime in
  if Native.owns_secret context token.secret
  then run runtime (fun () -> operation context token.secret) ~dispose:ignore
  else Error Error.Closed

let digest runtime token =
  let purpose = Purpose.name token.purpose in
  with_secret runtime token (fun context secret -> Native.token_digest context secret purpose)

let digest_to_string digest =
  Base64.encode_exn ~alphabet:Base64.uri_safe_alphabet ~pad:false digest

let digest_of_string _purpose wire =
  if valid_wire wire then
    match Base64.decode ~alphabet:Base64.uri_safe_alphabet ~pad:false wire with
    | Ok digest when String.length digest = 32 -> Ok digest
    | Ok _ | Error _ -> Error Error.Invalid_input
  else Error Error.Invalid_input

let matches runtime token digest =
  let purpose = Purpose.name token.purpose in
  with_secret runtime token (fun context secret -> Native.token_matches context secret purpose digest)

let token_to_wire runtime token = with_secret runtime token Native.token_to_wire
