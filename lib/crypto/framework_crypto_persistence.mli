(** Credential-repository access to canonical password verifiers.
    Serialized records are sensitive. Keep them in credential storage and
    associate them with the owning account in the repository. *)
module Password : sig
  val record_to_string : Framework_crypto.Password.record -> string

  (** Accepts only the bounded, canonical fixed-profile encoding. *)
  val record_of_string : string -> (Framework_crypto.Password.record, Framework_crypto.Error.t) result
end
