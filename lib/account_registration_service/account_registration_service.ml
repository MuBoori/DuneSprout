module C = Framework_crypto
module O = Account_registration
module Pg = Framework_db.Postgres
module M = Framework_mail
let ( let* ) = Result.bind

type worker = {
  pool : Pg.pool;
  token_runtime : C.runtime;
  keys : O.Mail.t C.Encryption.keyring;
  from : M.mailbox;
}
type t = { worker : worker; password_runtime : C.runtime }
type failure = Invalid_configuration | Crypto_unavailable | Storage_failed of Framework_db.Error.t
type dispatch = Idle | Discarded | Handed_off | Requeued | Unsent | Indeterminate
let worker ~pool ~token_runtime ~keys ~from = {pool; token_runtime; keys; from}
let bind ~pool ~token_runtime ~password_runtime ~keys ~from =
  if token_runtime == password_runtime then Error Invalid_configuration
  else Ok {worker=worker ~pool ~token_runtime ~keys ~from; password_runtime}
let crypto result = Result.map_error (fun _ -> Crypto_unavailable) result
let stored result = Result.map_error (fun error -> Storage_failed error) result

let request {worker=service;_} ~email =
  let runtime = service.token_runtime and keys = service.keys and pool = service.pool in
  let* token = crypto (C.Token.create runtime O.Verify.value) in
  let* draft = crypto (O.prepare ~runtime ~keys ~email token) in
  O.issue ~pool draft |> stored |> Result.map ignore

let subject = Option.get (M.subject "Verify your email")
let mail service delivery token =
  let to_ = M.mailbox (Account_model.Email.to_string (O.email delivery)) in
  let date = Framework_db.Db_time.to_epoch_ms (O.issued_at delivery) |> fun ms ->
    M.date ~unix_seconds:(Int64.div ms 1000L) in
  match to_, date with
  | Some recipient, Some date ->
      let text = "Enter the following code on the local /verify-email page.\n\n" ^ token ^
        "\n\nThe code expires fifteen minutes after it was requested." in
      Result.to_option (M.compose ~from:service.from ~to_:[recipient] ~date ~subject ~text ())
  | _ -> None

let dispatch_worker service sender =
  let* pending = stored (O.claim ~pool:service.pool) in
  match pending with
  | O.Empty -> Ok Idle
  | O.Discarded -> Ok Discarded
  | O.Claimed delivery ->
      let* raw = crypto (O.reveal ~runtime:service.token_runtime ~keys:service.keys delivery) in
      match mail service delivery raw with
      | None -> Ok Discarded
      | Some message ->
          match M.send sender message with
          | Ok () -> Ok Handed_off
          | Error M.Unavailable ->
              let* requeued = stored (O.retry_unsent ~pool:service.pool delivery) in
              Ok (if requeued then Requeued else Unsent)
          | Error (M.Full | M.Closed | M.Outcome_unknown) -> Ok Indeterminate

let dispatch_one service sender = dispatch_worker service.worker sender

let verify {worker=service;password_runtime} ~token ~password =
  match C.Token.parse service.token_runtime O.Verify.value token with
  | Error C.Error.Invalid_input -> Ok false
  | Error _ -> Error Crypto_unavailable
  | Ok token ->
      let* digest = crypto (C.Token.digest service.token_runtime token) in
      let* replacement = crypto (C.Password.hash password_runtime password) in
      stored (O.redeem ~pool:service.pool digest ~password:replacement)
