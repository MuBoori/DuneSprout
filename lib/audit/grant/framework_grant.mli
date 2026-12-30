(** Operator grants: the canonical signed text [framework.grant.v1], its
    class bounds and its verification ([framework-audit.grant]).

    A grant authorizes one production CLI invocation (or a bounded number of
    identical ones) of one compiled operation with its exact arguments. This
    library only encodes, decodes and verifies grants. No command presents
    or enforces a grant yet: the registry gate, the audit store's use table
    and the head pins are later work.

    Signing and verification use the provider's ML-DSA-65 under the
    dedicated [framework.grant.v1] purpose, which is distinct from the audit
    purpose [framework.audit.v1]: a signature made under one purpose does not
    verify under the other, even with the same seed. There is no algorithm
    field or selector. Issuing grants needs the operator seed and lives in
    the separate, restricted [framework-grant.issuer] library. This library
    has no database dependency, so verification cannot run inside a
    database checkout. *)

(** The purpose brand of operator grant keys. *)
type key

(** The dedicated [framework.grant.v1] signing purpose. *)
val purpose : key Framework_crypto.purpose

(** The fixed operator key ID [framework-operator-1], until rotation exists. *)
val key_id_text : string

(** The largest grant file, 16 KiB. *)
val max_bytes : int

(** The class of authority a grant carries. *)
type grant_class = Read | Write | Migration | External

val class_label : grant_class -> string
val class_of_label : string -> grant_class option

(** The canonical unsigned part of a grant. [installation] is [None] for the
    bootstrap form [installation=-]. [arguments] are the invocation's exact
    argv after the command name, excluding [--grant] and its value. *)
type unsigned = private {
  issuer : Framework_crypto.Key_id.t;
  grant : string;
  application : Framework_audit.application;
  version : Framework_audit.version;
  operation : Framework_audit.operation;
  grant_class : grant_class;
  installation : string option;
  not_before_ms : int64;
  expires_ms : int64;
  uses : int;
  arguments : string list;
}

(** Why a grant is refused. [Malformed]: not the exact bytes the encoder
    produces (extra, missing, reordered, duplicate or non-canonical fields,
    CR, NUL, over-length values, an [argc] mismatch or more than
    [max_bytes]). [Out_of_bounds]: [uses] or the lifetime outside the class
    bounds, or [installation=-] for an operation other than [audit:install]
    or a class other than [migration]. [Wrong_key]: the issuer is not the
    public key's ID. [Bad_signature]: the signature does not verify under
    [framework.grant.v1]. [Unavailable]: the crypto runtime failed. *)
type error = Malformed | Out_of_bounds | Wrong_key | Bad_signature | Unavailable

val error_code : error -> string

(** The class bounds as [(max_uses, max_lifetime_ms)]: [write], [migration]
    and [external] allow one use within 15 minutes, [read] at most 1024 uses
    within 24 hours. An operation the registry declares [unattended] allows
    at most 1440 uses within 24 hours. Every grant also needs
    [not_before_ms < expires_ms]. *)
val bounds : unattended:bool -> grant_class -> int * int64

(** Build the unsigned part. [grant] and a present [installation] are 32
    lowercase hex digits. Times are epoch milliseconds in
    [0, 253402300799999]. At most 32 arguments of at most 1024 bytes each,
    none containing NUL. Refuses with [Malformed] or [Out_of_bounds]. *)
val unsigned : unattended:bool -> issuer:Framework_crypto.Key_id.t -> grant:string ->
  application:Framework_audit.application -> version:Framework_audit.version ->
  operation:Framework_audit.operation -> grant_class:grant_class -> installation:string option ->
  not_before_ms:int64 -> expires_ms:int64 -> uses:int -> arguments:string list -> (unsigned, error) result

(** The canonical unsigned text, which is the signed message: the line
    [framework.grant.v1] then [issuer], [grant], [application], [version],
    [operation], [class], [environment=production], [installation],
    [not_before_ms], [expires_ms], [uses], [argc] and one [arg] line per
    argument, joined by single newlines with no trailing newline. Argument
    bytes outside [[A-Za-z0-9._:/=+@-]] are written as uppercase [%XX]. *)
val text : unsigned -> string

(** A grant: the unsigned part and its raw 3309-byte ML-DSA-65 signature. *)
type t = private { unsigned : unsigned; signature : string }

(** Pair an unsigned part with raw signature bytes; [Malformed] unless the
    signature is 3309 bytes. Nothing is verified. *)
val signed : unsigned -> string -> (t, error) result

(** The grant file: [text], then [\nsignature=] and the unpadded base64url
    signature, with no trailing newline. *)
val encode : t -> string

(** Accept only bytes that [encode] produces for a grant within the class
    bounds of [unattended]. The canonical form is checked before the bounds,
    so bytes the encoder never writes are [Malformed] even when they are also
    outside the bounds. The signature is not verified. *)
val decode : unattended:bool -> string -> (t, error) result

(** Verify the signature with the operator public key under
    [framework.grant.v1]. The issuer must be the key's ID. [before_verify]
    runs on the calling fiber immediately before the signature check, for
    reviewed instrumentation. Nothing else (time, operation, arguments,
    installation, uses) is checked here. *)
val verify : ?before_verify:(unit -> unit) -> Framework_crypto.runtime ->
  key Framework_crypto.Signing.public_key -> t -> (unit, error) result

(** The operator key pin: lowercase SHA-384 (96 hex digits) of the bytes
    ["framework.grant.v1.key\000"] followed by the raw public key. *)
val key_pin : Framework_crypto.runtime -> key Framework_crypto.Signing.public_key ->
  (string, Framework_crypto.Error.t) result
