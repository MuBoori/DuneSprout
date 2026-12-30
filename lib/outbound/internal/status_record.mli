(** The native helper's fixed status record: exactly one line, written before
    any relayed byte. Only [Profile_ok] may be followed by application data. *)

type profile = { handshake_ms : int; wire_out : int; wire_in : int }

type reason =
  | Wrong_name | Untrusted_root | Issuer_algorithm | Rsa_or_classical | Version | Group | Cipher
  | Resumption | Early_data | Helper_failed | Revoked | Alpn | Peer_aborted
  | Root_validity  (** the endpoint root is outside its validity period (E6) *)
  | Crl_stale      (** the endpoint CRL became stale after startup (E8) *)

type t = Profile_ok of profile | Refused of reason | Connect_timeout | Handshake_timeout | Connect_failed

(** [parse line] reads one status line without its newline; any other text
    (including [REFUSED environment] and [REFUSED arguments], which only a
    broken launch produces) is [None]. *)
val parse : string -> t option

(** The fixed wire label of a refusal reason. *)
val reason_label : reason -> string

(** The full fixed [PROFILE_OK] line, without its newline. *)
val profile_line : profile -> string

(** How a helper run that wrote [PROFILE_OK] ended, from its exit status (E6).
    Only [Complete] (status 0: the whole request was sent and the peer ended
    with close_notify) may be treated as a finished exchange, and even then the
    response parser alone judges completeness; bodies framed by connection
    close stay refused. [Failed] (1) is a local failure or a request or
    response cap; [Unclean_end] (2) is an end without close_notify, a TLS error
    or a peer close while the request was being sent ([Malformed_response]);
    [Deadline] (3) is the total deadline ([Timed_out]). *)
type ending = Complete | Failed | Unclean_end | Deadline

(** [ending status] classifies an exit status; any other status (including a
    signal) is [None]. *)
val ending : int -> ending option
