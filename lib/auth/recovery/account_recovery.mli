(** Reviewed account reset repository. This role is separate from ordinary
    account login, browser composition and application handlers. *)
module Reset : sig
  type t
  val value : t Framework_crypto.purpose
end

type digest = Reset.t Framework_crypto.Token.digest

(** Stage a fresh fifteen-minute token for an existing canonical active
    account. Replacing its slot invalidates the previous token. The caller
    owns the outer unit and must couple delivery evidence to that commit.
    [false] is a private outcome for absent or inactive accounts. *)
val issue :
  pool:Framework_db.Postgres.pool -> work:Framework_db.Postgres.Unit_of_work.t ->
  email:Account_model.Email.t -> digest -> (bool, Framework_db.Error.t) result

(** Consume a valid token and update the verifier, generation and credential
    revision atomically. Supply a record hashed outside database work.
    [Ok true] requires a confirmed outer commit. Never retry [Commit_unknown]
    blindly. Expired, consumed and stale credentials return [Ok false]. *)
val redeem :
  pool:Framework_db.Postgres.pool -> digest -> replacement:Framework_crypto.Password.record ->
  (bool, Framework_db.Error.t) result

module Outbox : sig
  module Purpose : sig
    type t
    val value : t Framework_crypto.purpose
  end
  type draft
  type delivery
  type poll = Empty | Skipped | Claimed of delivery

  (** Encrypt the bearer outside database work. The authenticated context
      binds the recipient and reset digest. *)
  val prepare : runtime:Framework_crypto.runtime ->
    keys:Purpose.t Framework_crypto.Encryption.keyring ->
    email:Account_model.Email.t -> Reset.t Framework_crypto.Token.t ->
    (draft, Framework_crypto.Error.t) result

  (** Insert or supersede the reset slot and its encrypted delivery job in
      the caller's one transaction. No mail capability is invoked here. *)
  val stage : pool:Framework_db.Postgres.pool -> work:Framework_db.Postgres.Unit_of_work.t ->
    draft -> (bool, Framework_db.Error.t) result

  (** Commit a claim and erase the stored ciphertext before releasing it
      for outside-transaction dispatch. No receipt follows an unknown commit. *)
  val claim : pool:Framework_db.Postgres.pool -> (poll, Framework_db.Error.t) result

  val email : delivery -> Account_model.Email.t
  val issued_at : delivery -> Framework_db.Db_time.t
  val reveal : runtime:Framework_crypto.runtime -> keys:Purpose.t Framework_crypto.Encryption.keyring ->
    delivery -> (string, Framework_crypto.Error.t) result

  (** Restore only a still-current claim after a definitely pre-handoff
      failure. The caller's mail sender must establish that outcome. *)
  val retry_unsent : pool:Framework_db.Postgres.pool -> delivery -> (bool, Framework_db.Error.t) result
end
