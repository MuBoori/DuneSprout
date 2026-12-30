(** Restricted outbound startup (outbound-01 Task 6; S1, S2, S6). Ordinary
    application code cannot name this module (policy root
    [Framework_outbound_startup]); the production entry point is
    [Framework_outbound_bootstrap], and tests use [Framework_outbound_testing].

    [with_started] runs once per process start. It copies the installed helper
    into a private 0700 snapshot only when its SHA-256 equals the expected
    digest, runs the helper's fail-closed profile self-check, reads the
    operator's trust manifest and each listed root and CRL once, and validates
    every root and CRL through the helper's [--check-material] mode. Every
    helper run has its own 5 s deadline; on expiry the helper is killed and
    reaped, and startup stops there (E8, fail fast): no further helper run is
    made, a self-check past its deadline disables every endpoint as
    [Profile_unavailable], and a material check past its deadline disables
    every endpoint as [Helper_refused]. Otherwise a failure disables only what
    it affects: a refused helper or a failed self-check disables every
    endpoint, an invalid manifest every endpoint, and a bad root or CRL only
    its endpoint. *)

type settings
type error = Invalid_settings

(** [settings] checks its arguments lexically: three canonical absolute paths
    (no empty, [.] or [..] segment, no control or space characters, at most
    1,024 bytes) and caps between 1 and 256 (defaults 32 resolutions and 64
    helpers). The files themselves are checked by [with_started]. *)
val settings : helper:string -> work_directory:string -> trust_manifest:string ->
  ?max_resolutions:int -> ?max_helpers:int -> unit -> (settings, error) result

(** [settings_of_environment ~read] reads [FRAMEWORK_OUTBOUND_HELPER],
    [FRAMEWORK_OUTBOUND_WORK_DIRECTORY] and [FRAMEWORK_OUTBOUND_TRUST_FILE]:
    all three ([Some]) or none ([None]); any other combination, or an invalid
    value, is [Invalid_settings]. *)
val settings_of_environment : read:(string -> string option) -> (settings option, error) result

type endpoint_state = { name : string; root_sha256 : string option;
                        revocation : [ `Crl of string | `No_revocation ];
                        disabled : Framework_outbound_internal.Error.disabled_reason option }

(** [state_json states] lists each endpoint in registry order: a ready
    endpoint as [{"name", "root_sha256", "revocation"}] with revocation
    [{"crl": "<sha256>"}] or ["no_revocation"], a disabled one as
    [{"name", "disabled": "<fixed reason>"}]. It never holds a path or any
    file content. *)
val state_json : endpoint_state list -> Yojson.Basic.t

(** [executable] is the private snapshot (valid only inside [with_started]'s
    callback, [None] when every endpoint is disabled before the manifest is
    read); [material name] is the in-memory state of a registered endpoint
    ([Disabled Not_configured] for any other name). *)
type started = { executable : string option; material : string -> Framework_outbound_internal.Material.state;
                 states : endpoint_state list; max_resolutions : int; max_helpers : int }

(** Raised by [with_started] when the helper snapshot or its directory cannot
    be removed (E8): after [run] returns (its result is then discarded) or
    after a refused copy. When [run] raises, its own exception is re-raised
    instead. *)
exception Cleanup_failed

(** [with_started env ~expected_sha256 settings registry run] verifies and
    snapshots the helper, validates the trust material and calls [run]. The
    snapshot and its directory are removed when [run] returns or raises. *)
val with_started : Eio_unix.Stdenv.base -> expected_sha256:string -> settings option ->
  Framework_outbound_internal.Registry.t -> (started -> 'a) -> 'a
