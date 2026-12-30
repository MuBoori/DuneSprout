(** Fixed database-backed admission for the account form and login policies. *)
open Framework_db

type t
type peer
type decision = Admitted | Exhausted of int

val of_pool : Postgres.pool -> (t, Error.t) result

(** Reject a different pool before checkout, then revalidate both fixed gate seeds. *)
val validate_pool : t -> Postgres.pool -> (unit, Error.t) result

(** Exactly four network-order IPv4 octets from the accepted direct peer. *)
val peer_of_ipv4 : string -> peer option

val reserve_form : t -> peer:peer -> (decision, Error.t) result
val reserve_login : t -> peer:peer -> identifier:Account_model.Email.t -> (decision, Error.t) result

type recovery
val recovery_of_pool : Postgres.pool -> (recovery, Error.t) result
val reserve_recovery_request : recovery -> peer:peer -> identifier:Account_model.Email.t option ->
  (decision, Error.t) result
val reserve_recovery_redeem : recovery -> peer:peer -> (decision, Error.t) result

type registration
val registration_of_pool : Postgres.pool -> (registration, Error.t) result
val reserve_registration_request : registration -> peer:peer -> identifier:Account_model.Email.t option ->
  (decision, Error.t) result
val reserve_registration_verify : registration -> peer:peer -> (decision, Error.t) result
