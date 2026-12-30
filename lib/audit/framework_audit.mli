(** Typed operator audit entries, the canonical signed messages v1 and v2
    and chain verification.

    Every field is a closed label, a validated identifier, an error code, a
    canonical trace or a decimal integer. Nothing here accepts argv,
    environment values, paths, messages or exception text. Signing and
    verification use the provider's ML-DSA-65 under the dedicated
    [framework.audit.v1] purpose and run on a crypto runtime supplied by
    reviewed composition, outside every database checkout. There is no
    algorithm selector. *)

(** The purpose brand of audit signing keys. *)
type key

(** The dedicated [framework.audit.v1] signing purpose. Reviewed composition
    loads the seed with
    [Framework_crypto_bootstrap.Provisioning.signing_private_key_of_seed]. *)
val purpose : key Framework_crypto.purpose

(** {1 Fields} *)

(** An envelope error code: 1–64 bytes of [a-z] and [_]. *)
type code
val code : string -> code option
val code_to_string : code -> string

(** A compiled command name: [^[a-z][a-z0-9_:-]*$], at most 64 bytes. *)
type operation
val operation : string -> operation option
val operation_to_string : operation -> string

(** An application name: [^[a-z][a-z0-9_-]*$], at most 64 bytes. *)
type application
val application : string -> application option
val application_to_string : application -> string

(** An application version: [^[0-9A-Za-z][0-9A-Za-z.+~_-]*$], at most 64 bytes. *)
type version
val version : string -> version option
val version_to_string : version -> string

type signal = Sigint | Sigterm
type outcome = Succeeded | Failed of code | Fatal | Interrupted of signal | Refused of code

(** [Database_read] and [External_effect] exist only in message v2. *)
type effect_kind = Database_write | Workspace_write | Database_read | External_effect
type environment = Production | Development | Test

(** The operator grant an entry records: its 16-byte nonce as 32 lowercase
    hex digits and the issuing key ID. Never the grant bytes, its arguments
    or its signature. *)
type grant_ref = private { grant : string; key_id : Framework_crypto.Key_id.t }

(** [None] unless [grant] is 32 lowercase hex digits. *)
val grant_ref : grant:string -> key_id:Framework_crypto.Key_id.t -> grant_ref option

(** An [Intent] precedes any effect. An [Outcome] carries the command's exit
    status, 0–255. *)
type event = Intent | Outcome of { outcome : outcome; exit_status : int }

(** The caller-supplied part of an entry. [grant] is the operator grant of
    the invocation, when it has one. *)
type draft = private {
  application : application;
  version : version;
  operation : operation;
  effect_kind : effect_kind;
  environment : environment;
  event : event;
  trace : Framework_core.Trace_id.t;
  grant : grant_ref option;
}

(** [None] for an exit status outside 0–255. The draft has no grant. *)
val draft : application:application -> version:version -> operation:operation ->
  effect_kind:effect_kind -> environment:environment -> event:event ->
  trace:Framework_core.Trace_id.t -> draft option

(** The same draft recording the invocation's grant. *)
val granted : grant_ref -> draft -> draft

(** {1 Canonical messages v1 and v2} *)

(** Message v1 ([framework.audit.v1]) is the logging-03 format, unchanged.
    Message v2 ([framework.audit.v2]) adds [grant] and [grant_key] after
    [key_id] and the effect kinds [database_read] and [external_effect]. The
    store appends v2 only; v1 entries are verified. *)
type message_version = V1 | V2

(** The message fields the store fixes before signing: the explicit chain
    position (1–1,048,576), the database time read before signing (epoch
    milliseconds), the PostgreSQL login, the signing key ID and the previous
    entry's signature ([None] only at position 1). *)
type unsigned = private {
  message_version : message_version;
  position : int64;
  time_ms : int64;
  login : string;
  key_id : Framework_crypto.Key_id.t;
  previous : string option;
  draft : draft;
}

(** A v1 message. [None] if a field is out of range, the previous signature
    is absent exactly when the position is not 1, or the draft carries a
    grant or a v2-only effect kind. A login is a lowercase PostgreSQL
    identifier, [^[a-z_][a-z0-9_]*$], at most 63 bytes. *)
val unsigned : position:int64 -> time_ms:int64 -> login:string ->
  key_id:Framework_crypto.Key_id.t -> previous:string option -> draft -> unsigned option

(** A v2 message, with the same field rules and any effect kind and grant. *)
val unsigned_v2 : position:int64 -> time_ms:int64 -> login:string ->
  key_id:Framework_crypto.Key_id.t -> previous:string option -> draft -> unsigned option

(** The exact message: the line [framework.audit.v1] or [framework.audit.v2]
    then one [name=value] line per field in fixed order, joined by a single
    newline with no trailing newline. Absent values are [-]. The previous
    signature is unpadded base64url or [genesis]. v2 adds [grant] (32 hex or
    [-]) and [grant_key] (key ID or [-]) after [key_id]. *)
val message : unsigned -> string

(** Accept only a message that [message] produces: refuses extra, missing,
    reordered, renamed or non-canonical fields, embedded newlines,
    over-length values, a v1 message with a v2-only effect kind and a v2
    grant without its key or a key without its grant. *)
val decode : string -> unsigned option

(** {1 Signing} *)

type signer

(** A signer for one private key. [before_sign] runs on the calling fiber
    immediately before each signature, for reviewed instrumentation. *)
val signer : ?before_sign:(unit -> unit) -> Framework_crypto.runtime ->
  key Framework_crypto.Signing.private_key -> signer
val signer_key_id : signer -> Framework_crypto.Key_id.t

(** The key pin: lowercase SHA-384 (96 hex digits) of the bytes
    ["framework.audit.v1.key\000"] followed by the raw public key. It
    identifies the installation's signing key in the store head. *)
val key_pin : Framework_crypto.runtime -> key Framework_crypto.Signing.public_key ->
  (string, Framework_crypto.Error.t) result

(** A signer that carries the public key derived with its private key and
    that key's pin. Every signature is verified with the public key before
    [sign] returns it, so a mismatched pair fails with [Invalid_input]. The
    key IDs must match. *)
val pinned_signer : ?before_sign:(unit -> unit) -> Framework_crypto.runtime ->
  key Framework_crypto.Signing.private_key -> key Framework_crypto.Signing.public_key ->
  (signer, Framework_crypto.Error.t) result

(** The pin of a pinned signer; [None] for an unpinned one. *)
val signer_pin : signer -> string option

(** {1 Stored form} *)

(** One stored entry in column form. The signature is unpadded base64url of
    the 3309-byte ML-DSA-65 signature. *)
type stored = {
  message_version : int;  (** 1 or 2. *)
  position : int64;
  time_ms : int64;
  application : string;
  version : string;
  operation : string;
  effect_kind : string;
  environment : string;
  phase : string;
  outcome : string option;
  code : string option;
  exit_status : int64 option;
  trace : string;
  login : string;
  key_id : string;
  grant : string option;      (** Always [None] in v1. *)
  grant_key : string option;  (** Present exactly when [grant] is. *)
  signature : string;
}

(** Sign the message on the signer's runtime and return its stored form. The
    key ID must equal the signer's. *)
val sign : signer -> unsigned -> (stored, Framework_crypto.Error.t) result

(** {1 Chain verification} *)

type reason =
  | Gap          (** The expected position is missing or out of order. *)
  | Malformed    (** A column is not canonical. *)
  | Wrong_key    (** The entry names a different key ID. *)
  | Bad_signature
  | Beyond_head  (** An entry follows the head in the same snapshot. *)
  | Head_mismatch (** The head does not name the last verified entry. *)
  | Time_order   (** The signed time is earlier than the previous entry's. *)
  | Wrong_login  (** The entry names a login other than the expected one. *)
  | Version_order (** A v1 entry follows a v2 entry. *)

type failure =
  | Invalid of { position : int64; reason : reason }
  | Crypto of Framework_crypto.Error.t

val reason_code : reason -> string

(** The verified prefix: the next expected position, the previous signature
    and the previous signed time (0 at genesis). *)
type state
val genesis : state
val verified : state -> int64
val last_signature : state -> string option

(** Verify the next entries in position order. Reports the first bad
    position. After a valid signature, an entry signed earlier than its
    predecessor is [Time_order], a v1 entry after a v2 entry is
    [Version_order] and, when [login] is given, an entry naming another login
    is [Wrong_login]. [before_verify] runs on the calling fiber
    immediately before each signature check, for reviewed instrumentation. *)
val verify_page : ?before_verify:(unit -> unit) -> ?login:string -> Framework_crypto.runtime ->
  key Framework_crypto.Signing.public_key -> state -> stored list -> (state, failure) result

(** Verify a whole chain from position 1 and return the last position. *)
val verify_chain : ?before_verify:(unit -> unit) -> ?login:string -> Framework_crypto.runtime ->
  key Framework_crypto.Signing.public_key -> stored list -> (int64, failure) result

(** Check a snapshot head against the verified prefix: same position, past
    genesis the same last signature (base64url), and the same last time as
    the last verified entry (0 at genesis). *)
val check_head : state -> position:int64 -> last_signature:string option -> last_time_ms:int64 ->
  (unit, failure) result
