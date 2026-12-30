(** Reviewed opt-in registration service; ordinary controllers see only
    the response selected from the linked anonymous account routes. *)
type t
type worker
type failure = Invalid_configuration | Crypto_unavailable | Storage_failed of Framework_db.Error.t
type dispatch = Idle | Discarded | Handed_off | Requeued | Unsent | Indeterminate

val bind : pool:Framework_db.Postgres.pool -> token_runtime:Framework_crypto.runtime ->
  password_runtime:Framework_crypto.runtime ->
  keys:Account_registration.Mail.t Framework_crypto.Encryption.keyring ->
  from:Framework_mail.mailbox -> (t, failure) result
val request : t -> email:Account_model.Email.t -> (unit, failure) result

(** The delivery-only composition needs a token runtime and worker pool.
    Account enrollment and password hashing are unavailable through this handle. *)
val worker : pool:Framework_db.Postgres.pool -> token_runtime:Framework_crypto.runtime ->
  keys:Account_registration.Mail.t Framework_crypto.Encryption.keyring ->
  from:Framework_mail.mailbox -> worker
val dispatch_worker : worker -> Framework_mail.sender -> (dispatch, failure) result

val dispatch_one : t -> Framework_mail.sender -> (dispatch, failure) result
val verify : t -> token:string -> password:Framework_crypto.Password.input ->
  (bool, failure) result
