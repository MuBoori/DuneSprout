(** The reviewed credential repository. Snapshot contents stay inside this owner. *)
open Framework_db

type snapshot
type candidate
type version

val read_candidate : Postgres.runtime Postgres.session -> Account_model.Email.t ->
  (candidate option, Error.t) result
(** One bounded read, for callers guarding the actual checkout. *)

val read_candidate_id : Postgres.runtime Postgres.session -> int64 ->
  ((candidate * Account_model.Email.t) option, Error.t) result
(** Reads the canonical identity associated with an already authenticated session. *)

val decode_candidate : candidate -> snapshot
(** Decode persisted evidence after the complete checkout returns. *)

val decode_mixed_candidate : candidate -> snapshot
(** Reviewed mixed-profile listener path. The default decoder accepts v1. *)

val find : Postgres.pool -> Account_model.Email.t -> (snapshot option, Error.t) result
(** Reads a bounded candidate and releases the checkout before decoding its verifier.
    Call outside any enclosing checkout or work. *)

val id : snapshot -> int64

val version : snapshot -> version
(** Immutable owner, generation and credential revision from this snapshot.
    Currency and transaction confirmation are checked independently. *)

val eligible_record : snapshot -> Framework_crypto.Password.record option
(** An ineligible or absent account must follow the dummy-password path. *)

val matches_locked : Postgres.Work.access -> snapshot -> (bool, Error.t) result
(** Locks by ID until the outer transaction ends and compares the persisted evidence.
    The locked read does not parse or verify the password record. *)

val active_generation : Postgres.Work.access -> id:int64 -> (int64 option, Error.t) result
(** Locks the account by ID and returns the current positive generation for a canonical active account. *)

module Provisioning : sig
  val stage : Postgres.Work.access -> email:Account_model.Email.t ->
    password:Framework_crypto.Password.record -> (int64 option, Error.t) result
  (** Stage an absent-only account insert within reviewed registration work. *)

  val insert : Postgres.pool -> email:Account_model.Email.t ->
    password:Framework_crypto.Password.record -> (int64, Error.t) result
  (** Only for separately authorized setup. Pass a record hashed before any checkout
      and an independently provisioned setup-role pool. Call outside all DB work. *)
end

(** Reviewed service only. The upgrade view is available exclusively to the
    explicitly provisioned promotion role. *)
module Rehash : sig
  val can_advance : snapshot -> bool
  (** The locked stage still verifies the exact current revision. *)

  val validate : Postgres.pool -> (unit, Error.t) result
  val stage : Postgres.Work.access -> snapshot -> Framework_crypto.Password.record ->
    (unit, Error.t) result
end
