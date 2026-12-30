(** Bounded cryptographic operations on a runtime supplied by trusted bootstrap. *)

type runtime = Framework_crypto_internal.Runtime.t
type 'p purpose = 'p Framework_crypto_internal.Purpose.t

module Error : sig
  type t = Framework_crypto_internal.Error.t =
    Invalid_input | Closed | Busy | Provider_unavailable | Crypto_failure | Authentication_failed

  val code : t -> string
  val message : t -> string
end

(** The namespace is validated once at initialization. *)
module Purpose (_ : sig val name : string end) () : sig
  type t
  val value : t purpose
end

module Key_id : sig
  type t = Framework_crypto_internal.Key_id.t
  val make : string -> (t, Error.t) result
  val to_string : t -> string
end

module Token : sig
  type 'p t = 'p Framework_crypto_internal.Token.t
  type 'p digest

  val create : runtime -> 'p purpose -> ('p t, Error.t) result

  (** Imports a credential in its canonical unpadded base64url form and binds
      it to this runtime. The supplied namespace determines the lookup digest. *)
  val parse : runtime -> 'p purpose -> string -> ('p t, Error.t) result
  val digest : runtime -> 'p t -> ('p digest, Error.t) result
  val digest_to_string : 'p digest -> string
  val digest_of_string : 'p purpose -> string -> ('p digest, Error.t) result
  val matches : runtime -> 'p t -> 'p digest -> (bool, Error.t) result
end

module Kem : sig
  type private_key = Framework_crypto_internal.Kem.private_key
  type public_key = Framework_crypto_internal.Kem.public_key
  type ciphertext
  type shared_secret

  val generate : runtime -> id:Key_id.t -> (private_key * public_key, Error.t) result
  val public_key_to_bytes : runtime -> public_key -> (string, Error.t) result
  val public_key_of_bytes : runtime -> id:Key_id.t -> string -> (public_key, Error.t) result
  val private_key_id : private_key -> Key_id.t
  val public_key_id : public_key -> Key_id.t
  val ciphertext_to_bytes : ciphertext -> string
  val ciphertext_of_bytes : string -> (ciphertext, Error.t) result
  val encapsulate : runtime -> public_key -> (ciphertext * shared_secret, Error.t) result
  (* A correctly sized modified ciphertext yields an implicit-rejection secret. *)
  val decapsulate : runtime -> private_key -> ciphertext -> (shared_secret, Error.t) result
  val equal_secret : runtime -> shared_secret -> shared_secret -> (bool, Error.t) result
  val destroy_private_key : private_key -> unit
  val destroy_public_key : public_key -> unit
  val destroy_shared_secret : shared_secret -> unit
end

module Signing : sig
  type 'p private_key = 'p Framework_crypto_internal.Signing.private_key
  type 'p public_key = 'p Framework_crypto_internal.Signing.public_key
  type 'p signature

  val generate : runtime -> 'p purpose -> id:Key_id.t -> ('p private_key * 'p public_key, Error.t) result
  val public_key_to_bytes : runtime -> 'p public_key -> (string, Error.t) result
  val public_key_of_bytes : runtime -> 'p purpose -> id:Key_id.t -> string -> ('p public_key, Error.t) result
  val private_key_id : 'p private_key -> Key_id.t
  val public_key_id : 'p public_key -> Key_id.t
  val sign : runtime -> 'p purpose -> 'p private_key -> string -> ('p signature, Error.t) result
  val verify : runtime -> 'p purpose -> 'p public_key -> message:string -> 'p signature -> (bool, Error.t) result
  val signature_to_bytes : 'p signature -> string
  val signature_of_bytes : 'p purpose -> string -> ('p signature, Error.t) result
  val destroy_private_key : 'p private_key -> unit
  val destroy_public_key : 'p public_key -> unit
end

module Password : sig
  type input = Framework_crypto_internal.Password.input
  type record = Framework_crypto_internal.Password.record

  (** Validates 1 through 1024 bytes, including embedded NUL bytes.
      Password strings follow the OCaml heap lifetime. *)
  val input : string -> (input, Error.t) result

  (** Uses Argon2id v0x13 with 64 MiB, three passes and four lanes, using
      one processing thread and a fresh 16-byte salt per record. *)
  val hash : runtime -> input -> (record, Error.t) result

  (** Checks the password against a record using the same fixed profile. *)
  val verify : runtime -> input -> record -> (bool, Error.t) result
end

module Encryption : sig
  type 'p key = 'p Framework_crypto_internal.Encryption.key
  type 'p keyring
  type 'p envelope

  val generate_key : runtime -> 'p purpose -> id:Key_id.t -> ('p key, Error.t) result
  val key_id : 'p key -> Key_id.t
  val destroy_key : 'p key -> unit

  (** Writes select the current key. Reads can select any retained live key.
      All members must have distinct IDs and belong to the same open runtime. *)
  val keyring : current:'p key -> previous:'p key list -> ('p keyring, Error.t) result
  val seal : runtime -> 'p keyring -> context:string -> string -> ('p envelope, Error.t) result
  val open_ : runtime -> 'p keyring -> context:string -> 'p envelope -> (string, Error.t) result
  val envelope_to_bytes : 'p envelope -> string

  (** Checks framing and assigns a purpose brand. [open_] authenticates the
      wire bytes, purpose and context before returning plaintext. *)
  val envelope_of_bytes : 'p purpose -> string -> ('p envelope, Error.t) result
end
