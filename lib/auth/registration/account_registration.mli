(** Reviewed registration store. The opaque pending value has an address and
    a sealed verification message, with no password until redemption. *)
module Verify : sig type t val value : t Framework_crypto.purpose end
module Mail : sig type t val value : t Framework_crypto.purpose end
type digest = Verify.t Framework_crypto.Token.digest
type draft
type delivery
type poll = Empty | Discarded | Claimed of delivery

val prepare : runtime:Framework_crypto.runtime ->
  keys:Mail.t Framework_crypto.Encryption.keyring -> email:Account_model.Email.t ->
  Verify.t Framework_crypto.Token.t -> (draft, Framework_crypto.Error.t) result

(** Commit the pending credential and encrypted job together. A registered
    address or exhausted pending capacity has no external side effect. *)
val issue : pool:Framework_db.Postgres.pool -> draft -> (bool, Framework_db.Error.t) result

(** With a verifier hashed outside database work, atomically consume the
    current credential and enroll an active, verified account if absent. *)
val redeem : pool:Framework_db.Postgres.pool -> digest ->
  password:Framework_crypto.Password.record -> (bool, Framework_db.Error.t) result

(** Commit the claim and erase SQL ciphertext before exposing a handle to
    the delivery owner. Never dispatch on an unknown claim commit. *)
val claim : pool:Framework_db.Postgres.pool -> (poll, Framework_db.Error.t) result
val email : delivery -> Account_model.Email.t
val issued_at : delivery -> Framework_db.Db_time.t
val reveal : runtime:Framework_crypto.runtime ->
  keys:Mail.t Framework_crypto.Encryption.keyring -> delivery ->
  (string, Framework_crypto.Error.t) result
val retry_unsent : pool:Framework_db.Postgres.pool -> delivery -> (bool, Framework_db.Error.t) result
