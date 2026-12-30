type input
type record

val input : string -> (input, Error.t) result
val hash : Runtime.t -> input -> (record, Error.t) result
val verify : Runtime.t -> input -> record -> (bool, Error.t) result

val record_to_string : record -> string
val record_of_string : string -> (record, Error.t) result

(** Internal qualification surface for the four-pass candidate. The ordinary
    parser and default hash continue to use the current three-pass profile. *)
module Candidate : sig
  type verification = Rejected | Accepted | Upgrade of record
  type dummies

  val record_of_string : string -> (record, Error.t) result

  (** Prepare both dummy records before handling requests. *)
  val prepare_dummies : Runtime.t -> input -> (dummies, Error.t) result

  (** Every successful submission performs a three-pass derivation followed by
      a four-pass derivation in one bounded worker job. Only a successful match
      against a current stored record with [promote] enabled produces a replacement. A missing record
      always returns [Rejected], even for the dummy input. *)
  val verify_and_prepare : Runtime.t -> dummies:dummies -> promote:bool -> input -> record option ->
    (verification, Error.t) result
end
