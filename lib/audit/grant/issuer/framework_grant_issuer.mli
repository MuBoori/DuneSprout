(** Operator grant issuance for the separate [framework-grant] executable
    ([framework-grant.issuer]). Privileged and restricted: ordinary code,
    generated applications, the demo and [framework-scheduler] cannot name or
    link it. It opens no database connection and no listener.

    The operator seed is a 32-byte file created by [key_init] and read only
    by [issue]; it is never printed, logged or returned. Seed and grant files
    are created exclusively ([O_EXCL]) with mode 0600, the seed only in an
    owned 0700 directory at a canonical absolute path reached without
    symbolic links. *)

(** [FRAMEWORK_OPERATOR_KEY_FILE]: the private 32-byte operator signing
    seed. *)
val key_file_setting : string

type failure = { status : int; code : string; message : string }

(** [grant:key-init]: exclusively create the seed at
    [FRAMEWORK_OPERATOR_KEY_FILE] and return only its status, key ID and
    unpadded base64url public key. *)
val key_init : unit -> (Yojson.Basic.t, failure) result

(** A parsed [grant:issue] request. Every value is the raw text given by the
    operator and is validated by [preview] and [issue]. [lifetime_s] and
    [uses] are canonical decimals; [installation] is 32 lowercase hex digits
    or [-]. [arguments] never contains [--grant] or [--grant=VALUE], and
    before its first [--] no abbreviation of [--grant] of three bytes or more
    ([--g], [--gr], [--gra], [--gran], alone or with [=VALUE]); such a request
    is [invalid_grant_request]. *)
type request = {
  application : string;
  version : string;
  operation : string;
  grant_class : string;
  installation : string;
  lifetime_s : string;
  uses : string;
  unattended : bool;
  arguments : string list;
}

(** [grant:issue --pretend]: the canonical unsigned text of a grant that
    starts now, for review. Reads no seed and writes nothing. The nonce and
    times differ from a later [issue]. *)
val preview : request -> (string, failure) result

(** [grant:issue]: sign a grant that starts now with the operator seed and
    write it exclusively to [output], a new 0600 file at a canonical
    absolute path in a directory that is owned by the operator, not writable
    by group or others and reached without symbolic links. A missing
    [output] is [invalid_output]. The directory check and the exclusive
    create are separate path lookups (there is no [openat]): an ancestor
    that another user can rename is not detected, so keep grant output
    under the operator's own directories. Returns a summary without the
    signature, argument values or paths. A seed file that fails custody is
    [invalid_configuration]; a crypto runtime or provider failure is
    [operation_failed]. *)
val issue : output:string option -> request -> (Yojson.Basic.t, failure) result

(** Sign [unsigned] and verify the signature with [public_key] before
    returning it, so a mismatched pair fails with [Invalid_input]. For
    reviewed composition and tests. *)
val sign : Framework_crypto.runtime -> Framework_grant.key Framework_crypto.Signing.private_key ->
  Framework_grant.key Framework_crypto.Signing.public_key -> Framework_grant.unsigned ->
  (Framework_grant.t, Framework_crypto.Error.t) result
