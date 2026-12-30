(** Reviewed local recovery service composition. Neither the request nor
    redemption facade exports bearer strings to ordinary application code. *)
type t
type failure = Invalid_configuration | Crypto_unavailable | Storage_failed of Framework_db.Error.t
type dispatch = Idle | Discarded | Handed_off | Requeued | Unsent | Indeterminate

type producer
type worker

val producer : pool:Framework_db.Postgres.pool -> token_runtime:Framework_crypto.runtime ->
  password_runtime:Framework_crypto.runtime ->
  keys:Account_recovery.Outbox.Purpose.t Framework_crypto.Encryption.keyring ->
  (producer, failure) result
val request_producer : producer -> email:Account_model.Email.t -> (unit, failure) result
val redeem_producer : producer -> token:string -> password:Framework_crypto.Password.input ->
  (bool, failure) result

val worker : pool:Framework_db.Postgres.pool -> token_runtime:Framework_crypto.runtime ->
  keys:Account_recovery.Outbox.Purpose.t Framework_crypto.Encryption.keyring ->
  from:Framework_mail.mailbox -> worker
val dispatch_worker : worker -> Framework_mail.sender -> (dispatch, failure) result

val bind : pool:Framework_db.Postgres.pool -> token_runtime:Framework_crypto.runtime ->
  password_runtime:Framework_crypto.runtime ->
  keys:Account_recovery.Outbox.Purpose.t Framework_crypto.Encryption.keyring ->
  from:Framework_mail.mailbox -> (t, failure) result

(** Returns the same success for existing and absent accounts. Only a
    confirmed issue transaction can leave a dispatchable encrypted job. *)
val request : t -> email:Account_model.Email.t -> (unit, failure) result

(** Claim and commit before handing an opaque mail to the injected sender.
    Only a definite pre-handoff failure can restore the same current job. *)
val dispatch_one : t -> Framework_mail.sender -> (dispatch, failure) result

(** Check the branded credential, hash outside the database checkout and
    consume atomically. An unknown commit is never mapped to success. *)
val redeem : t -> token:string -> password:Framework_crypto.Password.input ->
  (bool, failure) result
