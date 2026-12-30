type disabled_reason = Not_configured | Trust_manifest_invalid | Root_unreadable | Root_algorithm | Root_invalid
  | Root_validity | Crl_unreadable | Crl_algorithm | Crl_signature | Crl_stale | Profile_unavailable
  | Helper_refused
type phase = Resolve | Connect | Handshake | Idle | Total
type redirect_reason = Not_allowed | Undeclared_target | Hop_limit | Bad_status
type t = Endpoint_unknown | Endpoint_disabled of disabled_reason | Overloaded | Method_not_allowed | Path_refused
  | Header_refused | Body_too_large | Grant_required | Grant_refused | Resolve_failed
  | Address_refused of Address.category | Connect_failed | Tls_refused of Status_record.reason | Helper_broken
  | Timeout of phase | Response_too_large | Malformed_response | Redirect_refused of redirect_reason
  | Retry_exhausted of t | Outcome_unknown | Cancelled

let disabled_label = function
  | Not_configured -> "not_configured" | Trust_manifest_invalid -> "trust_manifest_invalid"
  | Root_unreadable -> "root_unreadable" | Root_algorithm -> "root_algorithm" | Root_invalid -> "root_invalid"
  | Root_validity -> "root_validity"
  | Crl_unreadable -> "crl_unreadable" | Crl_algorithm -> "crl_algorithm" | Crl_signature -> "crl_signature"
  | Crl_stale -> "crl_stale" | Profile_unavailable -> "profile_unavailable" | Helper_refused -> "helper_refused"

let phase_label = function
  | Resolve -> "resolve" | Connect -> "connect" | Handshake -> "handshake" | Idle -> "idle" | Total -> "total"

let redirect_label = function
  | Not_allowed -> "not_allowed" | Undeclared_target -> "undeclared_target"
  | Hop_limit -> "hop_limit" | Bad_status -> "bad_status"

let rec code = function
  | Endpoint_unknown -> "endpoint_unknown"
  | Endpoint_disabled r -> "endpoint_disabled:" ^ disabled_label r
  | Overloaded -> "overloaded" | Method_not_allowed -> "method_not_allowed" | Path_refused -> "path_refused"
  | Header_refused -> "header_refused" | Body_too_large -> "body_too_large" | Grant_required -> "grant_required"
  | Grant_refused -> "grant_refused" | Resolve_failed -> "resolve_failed"
  | Address_refused c -> "address_refused:" ^ Address.category_label c
  | Connect_failed -> "connect_failed" | Helper_broken -> "helper_broken"
  | Tls_refused r -> "tls_refused:" ^ Status_record.reason_label r
  | Timeout p -> "timeout:" ^ phase_label p
  | Response_too_large -> "response_too_large" | Malformed_response -> "malformed_response"
  | Redirect_refused r -> "redirect_refused:" ^ redirect_label r
  | Retry_exhausted e -> "retry_exhausted:" ^ code e
  | Outcome_unknown -> "outcome_unknown" | Cancelled -> "cancelled"
