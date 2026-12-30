module C = Framework_crypto
module R = Account_recovery
module O = R.Outbox
module Pg = Framework_db.Postgres
module M = Framework_mail
let ( let* ) = Result.bind

type producer = {
  pool : Pg.pool;
  token_runtime : C.runtime;
  password_runtime : C.runtime;
  keys : O.Purpose.t C.Encryption.keyring;
}
type worker = {delivery_pool:Pg.pool; runtime:C.runtime; delivery_keys:O.Purpose.t C.Encryption.keyring; from:M.mailbox}
type t = {producer:producer; delivery:worker}
type failure = Invalid_configuration | Crypto_unavailable | Storage_failed of Framework_db.Error.t
type dispatch = Idle | Discarded | Handed_off | Requeued | Unsent | Indeterminate
let producer ~pool ~token_runtime ~password_runtime ~keys =
  if token_runtime == password_runtime then Error Invalid_configuration
  else Ok {pool; token_runtime; password_runtime; keys}

let worker ~pool ~token_runtime ~keys ~from =
  {delivery_pool=pool;runtime=token_runtime;delivery_keys=keys;from}

let bind ~pool ~token_runtime ~password_runtime ~keys ~from =
  let* producer = producer ~pool ~token_runtime ~password_runtime ~keys in
  Ok {producer;delivery=worker ~pool ~token_runtime ~keys ~from}
let crypto result = Result.map_error (fun _ -> Crypto_unavailable) result
let stored result = Result.map_error (fun error -> Storage_failed error) result

let request_producer service ~email =
  let runtime = service.token_runtime and keys = service.keys and pool = service.pool in
  let* token = crypto (C.Token.create runtime R.Reset.value) in
  let* draft = crypto (O.prepare ~runtime ~keys ~email token) in
  Pg.Unit_of_work.run (Pg.unit_of_work pool) (fun work -> O.stage ~pool ~work draft)
  |> stored |> Result.map ignore

let subject = Option.get (M.subject "Local password reset")
let mail service delivery token =
  let to_ = M.mailbox (Account_model.Email.to_string (O.email delivery)) in
  let date = Framework_db.Db_time.to_epoch_ms (O.issued_at delivery) |> fun ms ->
    M.date ~unix_seconds:(Int64.div ms 1000L) in
  match to_, date with
  | Some recipient, Some date ->
      let text = "Enter the following code on the local password reset page.\n\n" ^ token ^
        "\n\nThe code expires fifteen minutes after it was requested." in
      Result.to_option (M.compose ~from:service.from ~to_:[recipient] ~date ~subject ~text ())
  | _ -> None

let dispatch_worker service sender =
  let* pending = stored (O.claim ~pool:service.delivery_pool) in
  match pending with
  | O.Empty -> Ok Idle
  | O.Skipped -> Ok Discarded
  | O.Claimed delivery ->
      let* raw = crypto (O.reveal ~runtime:service.runtime ~keys:service.delivery_keys delivery) in
      match mail service delivery raw with
      | None -> Ok Discarded
      | Some message ->
          match M.send sender message with
          | Ok () -> Ok Handed_off
          | Error M.Unavailable ->
              let* requeued = stored (O.retry_unsent ~pool:service.delivery_pool delivery) in
              Ok (if requeued then Requeued else Unsent)
          | Error (M.Full | M.Closed | M.Outcome_unknown) -> Ok Indeterminate

let redeem_producer service ~token ~password =
  match C.Token.parse service.token_runtime R.Reset.value token with
  | Error C.Error.Invalid_input -> Ok false
  | Error _ -> Error Crypto_unavailable
  | Ok token ->
      let* digest = crypto (C.Token.digest service.token_runtime token) in
      let* replacement = crypto (C.Password.hash service.password_runtime password) in
      stored (R.redeem ~pool:service.pool digest ~replacement)


let request service = request_producer service.producer
let redeem service = redeem_producer service.producer
let dispatch_one service = dispatch_worker service.delivery
