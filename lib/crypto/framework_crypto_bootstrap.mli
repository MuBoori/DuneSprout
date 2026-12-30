(** Reviewed composition roots own the runtime and its resource budgets. *)

module Admission : sig
  (** A shared limit for independently owned runtimes across domains. *)
  type t
  val create : workers:int -> max_waiting:int -> (t, Framework_crypto.Error.t) result
  (** [workers] is 1–4 and [max_waiting] is 0–64. *)
end

(** Pass the Eio domain manager from the bootstrap environment. The executor
    owns fresh, dedicated worker domains. A custom manager must preserve this
    lifecycle and allow the worker domain's exit callbacks to complete. *)
val with_runtime :
  domain_mgr:_ Eio.Domain_manager.t -> ?workers:int -> ?max_waiting:int ->
  (Framework_crypto.runtime -> ('a, Framework_crypto.Error.t) result) ->
  ('a, Framework_crypto.Error.t) result

(** Shared admission bounds execution and waiting across participating runtimes
    in addition to their local limits. Each runtime owns its executor. *)
val with_shared_runtime :
  domain_mgr:_ Eio.Domain_manager.t -> admission:Admission.t -> ?workers:int -> ?max_waiting:int ->
  (Framework_crypto.runtime -> ('a, Framework_crypto.Error.t) result) ->
  ('a, Framework_crypto.Error.t) result

module Provisioning : sig
  (** Returns the credential for delivery at the boundary. The returned OCaml
      string can remain in the heap until garbage collected. *)
  val token_to_wire :
    Framework_crypto.runtime -> 'p Framework_crypto.Token.t ->
    (string, Framework_crypto.Error.t) result

  (** Import snapshots the exclusively owned input before worker submission.
      Export returns the key's label and a fresh mutable seed. Managed copies
      can remain in the OCaml heap until garbage collected. *)
  open Framework_crypto
  val kem_private_key_of_seed : runtime -> id:Key_id.t -> bytes -> (Kem.private_key * Kem.public_key, Error.t) result
  val kem_private_key_to_seed : runtime -> Kem.private_key -> (Key_id.t * bytes, Error.t) result
  val signing_private_key_of_seed : runtime -> 'p purpose -> id:Key_id.t -> bytes ->
    ('p Signing.private_key * 'p Signing.public_key, Error.t) result
  val signing_private_key_to_seed : runtime -> 'p Signing.private_key -> (Key_id.t * bytes, Error.t) result

  (** Import snapshots 32 exclusively owned bytes before yielding. Export
      returns the stored ID and a fresh mutable copy in the managed heap. *)
  val encryption_key_of_master : runtime -> 'p purpose -> id:Key_id.t -> bytes -> ('p Encryption.key, Error.t) result
  val encryption_key_to_master : runtime -> 'p Encryption.key -> (Key_id.t * bytes, Error.t) result
end
