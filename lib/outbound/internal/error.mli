(** The closed outbound error type (outbound-01). Every value maps to one
    fixed code; no text from the network, the operator's files or the helper
    ever reaches a code. *)

(** Why startup disabled an endpoint (S1, S2, S6; [Root_validity] is E6/E7). *)
type disabled_reason =
  | Not_configured          (** no settings, or no trust-manifest line for the endpoint *)
  | Trust_manifest_invalid  (** the trust manifest is unreadable, refused by custody or malformed *)
  | Root_unreadable         (** the root file is missing, unreadable or refused by custody *)
  | Root_algorithm          (** the root is not ML-DSA-65 (for example RSA or ML-DSA-44) *)
  | Root_invalid            (** the root is malformed, not a CA or not self-signed *)
  | Root_validity           (** the root is outside its validity period *)
  | Crl_unreadable          (** the CRL file is missing, unreadable or refused by custody *)
  | Crl_algorithm           (** the CRL is malformed or not signed with ML-DSA-65 *)
  | Crl_signature           (** the CRL is not signed by the endpoint root *)
  | Crl_stale               (** the CRL is not yet valid or past its next update *)
  | Profile_unavailable     (** the helper's profile self-check failed (fail closed) *)
  | Helper_refused          (** the helper failed custody or digest checks, or gave no fixed answer in time *)

type phase = Resolve | Connect | Handshake | Idle | Total

(** Why a redirect response was not followed. *)
type redirect_reason =
  | Not_allowed        (** the called endpoint, or the one that answered, does not follow redirects *)
  | Undeclared_target  (** no single valid [https] Location of a registered endpoint this one may lead to *)
  | Hop_limit
  | Bad_status         (** a 3xx status other than 301, 302, 303, 307, 308 (and 304, a normal response) *)

type t =
  | Endpoint_unknown | Endpoint_disabled of disabled_reason | Overloaded | Method_not_allowed | Path_refused
  | Header_refused | Body_too_large | Grant_required | Grant_refused | Resolve_failed
  | Address_refused of Address.category
  | Connect_failed  (** the server refused the connection or could not be reached (E10) *)
  | Tls_refused of Status_record.reason
                    (** the helper reported a refusal; [Helper_failed] only when the helper itself reported it *)
  | Helper_broken   (** the helper process itself failed: not spawned, no valid status line, or an abnormal end (E10) *)
  | Timeout of phase | Response_too_large | Malformed_response
  | Redirect_refused of redirect_reason
                    (** the server answered with a complete redirect response, so the request was delivered *)
  | Retry_exhausted of t  (** the last of several attempts failed, with this cause *)
  | Outcome_unknown (** a non-idempotent request without an idempotency key may have reached the server,
                        and the call failed then or on a later redirect hop *)
  | Cancelled       (** the client is closed or its switch ended; the request was not sent or is safe to retry *)

(** The fixed label of a disabled reason, e.g. ["root_validity"]. *)
val disabled_label : disabled_reason -> string

(** The fixed code of an error, e.g. ["endpoint_disabled:root_validity"],
    ["tls_refused:wrong_name"] or ["retry_exhausted:timeout:connect"]. *)
val code : t -> string
