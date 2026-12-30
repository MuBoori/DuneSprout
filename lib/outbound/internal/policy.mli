(** Pure redirect and retry decisions (outbound-01 Task 8; D6, E11). The call
    engine ({!Client}) applies them. *)

type location = { host : string; port : int; path : string; query : string option }

(** 301, 302, 303, 307 and 308. *)
val is_redirect : int -> bool

(** [location ~base value] reads a [Location] value received from [base]: an
    absolute URL that starts with [https://] (lower case; port 443 unless
    given) or a path that starts with one [/]. [None] for anything else:
    another scheme, a relative or scheme-relative reference, user
    information, a fragment, an IP literal, a host that is not a canonical
    DNS name, a non-canonical port, a control, space or DEL, or more than
    2048 bytes. The path and query are not checked here
    ({!Request.redirect}). *)
val location : base:Endpoint.t -> string -> location option

(** An [External] endpoint never redirects to an [Internal] one, so a server
    outside cannot steer requests to internal services. *)
val may_redirect : from:Endpoint.t -> target:Endpoint.t -> bool

(** A redirect answered by an [Internal] endpoint never takes a request body
    to an [External] one (spec Amendment 4, E12). *)
val may_send_body : from:Endpoint.t -> target:Endpoint.t -> bool

(** What is left of a call's total deadline, for the helper's own copy of
    it: rounded up, so that the helper never ends a call before the engine
    does, and at least 1. *)
val remaining_ms : total_ms:int -> elapsed:Mtime.Span.t -> int

type retry = Retry_after_ms of int | Stop

(** [Connect_failed], [Timeout Connect], [Timeout Handshake] and
    [Tls_refused Helper_failed]; nothing else. *)
val retryable_before_write : Error.t -> bool

(** [retry policy ~eligible ~attempt ~random outcome] decides after attempt
    number [attempt] (from 1). It is [Stop] unless the policy retries, the
    call is [eligible], the budget is not spent and [outcome] is a declared
    status, a {!retryable_before_write} error, or [`After_write
    (Malformed_response, true)]: the flag says that the connection ended
    without one response byte. A timeout, a broken helper or a helper's own
    local failure after the write is never retried.

    The delay lies between half of and the whole of [base_backoff_ms *
    2^(attempt - 1)], capped at [max_backoff_ms], without overflow for any
    attempt number. [random bound] must be in [0, bound). *)
val retry : Endpoint.retry_policy -> eligible:bool -> attempt:int -> random:(int -> int) ->
  [ `Status of int | `Before_write of Error.t | `After_write of Error.t * bool ] -> retry

(** A self-seeded random state for {!retry}, usable from any domain. It is
    for spreading load, not for secrets. *)
type jitter
val jitter : unit -> jitter
val draw : jitter -> int -> int
