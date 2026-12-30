(** The outbound call engine (outbound-01 Tasks 7 and 8): one reviewed helper
    process per connection, phase deadlines, caller cancellation, caps, and
    declared redirects and retries.

    [call] checks, in this order, each step failing before the next starts:
    the endpoint value is the registered one ([Endpoint_unknown]); the client
    is open ([Cancelled]); the scope admits it ([Grant_required],
    [Grant_refused]); its trust material is ready ([Endpoint_disabled]); the
    request is admitted ([Method_not_allowed], [Path_refused],
    [Header_refused], [Body_too_large], also for a request whose wire form
    exceeds the helper's request limit); a per-endpoint slot is free
    ([Overloaded]). The total deadline then starts and covers: one resolution
    under the resolve deadline and the process-wide resolution cap
    ([Overloaded], [Timeout Resolve], [Resolve_failed]); admission of every
    answer ([Address_refused]); a process-wide helper slot ([Overloaded]);
    the helper spawn with fixed arguments (the canonical text of exactly the
    admitted address bytes) and the fixed environment
    [LC_ALL=C OPENSSL_CONF=/dev/null]; the root and CRL frames and the fixed
    status line within connect + handshake + 1 s ([Timeout Connect],
    [Timeout Handshake], also for a helper that is silent past that deadline,
    whose phase the engine cannot know; [Connect_failed] when the helper
    reports that the server refused the connection or could not be reached;
    [Tls_refused], with [Helper_failed] only when the helper itself reported
    [REFUSED helper_failed]; [Endpoint_disabled Root_validity] or
    [Endpoint_disabled Crl_stale] when the clock has moved the material out of
    its validity since startup); the request; the strict bounded response
    parse with a per-read idle deadline ([Timeout Idle],
    [Response_too_large], [Malformed_response]); then the end of the relay,
    which allows the helper 1 s to exit after its output ended.
    [Helper_broken] means that the helper process itself failed the engine
    (E10): it could not be spawned or written to, gave no status line or one
    that does not parse or fit, ended by a signal or an unlisted exit status,
    or did not exit in that second.
    A response is returned only when the parser accepts it, no byte follows
    it, the helper exits 0 (the peer ended with close_notify after the whole
    request) and it has no [Content-Encoding] other than [identity]; an
    unclean end or a cap exceeded is [Malformed_response] and the helper's
    total deadline is [Timeout Total].

    {b Redirects.} A response with a 3xx status other than 304 is never
    returned. It is followed only for 301, 302, 303, 307 and 308
    ([Redirect_refused Bad_status] otherwise), only if both the called
    endpoint and the endpoint that answered follow redirects ([Not_allowed]
    otherwise), and at most the called endpoint's [max_hops] times
    ([Hop_limit]). Exactly one [Location] header must name, by
    {!Policy.location} and {!Registry.match_target}, a registered endpoint,
    and an [External] endpoint never leads to an [Internal] one
    ([Undeclared_target] otherwise). A redirect answered by an [Internal]
    endpoint to an [External] one is [Not_allowed] when the next request
    would carry a body (E12). The hop then passes the checks above
    again for the target endpoint: open client, scope, material, request
    admission of the rewritten request ({!Request.redirect}), a slot of the
    target endpoint, which is held together with those the call already holds
    (a hop back to one of them needs no second slot), and address admission
    under the target's class. Secret header values are dropped at the first
    change of host or port and on every later hop. Each host is resolved at
    most once per call.

    {b Retries.} Each hop follows its own endpoint's retry policy, and
    [attempts] in the response counts the final hop's attempts. {!Policy.retry}
    decides; only a call whose original request is idempotent or keyed is ever
    retried. Every attempt sends the same bytes. When the last attempt
    ended with a declared status that response is returned; when it failed
    after an earlier attempt the error is [Retry_exhausted] with the last
    cause, except [Timeout Total]. The slots stay held during the backoff.

    The called endpoint's total deadline covers every hop, attempt and
    backoff; a target endpoint's own [total_ms] is not used, its other limits
    and deadlines are.

    {b Expiry.} The client and the scope are checked again immediately before
    each helper is spawned ([Cancelled], [Grant_refused], never inside
    [Retry_exhausted]): nothing starts after a grant has expired, however long
    the lookup or the backoff took.

    {b Delivery.} Once a request that is neither idempotent nor keyed, as the
    caller made it, has been handed to a helper, every later failure of the
    call is [Outcome_unknown], which takes precedence over every code above,
    whatever fails: that exchange, a later hop (also before it connects), the
    total deadline or the end of the client's switch. The one exception is
    [Redirect_refused]: it always means that the server answered with a
    complete redirect response, so the request was delivered.

    Caller cancellation propagates as Eio cancellation. A call made from a
    fiber that outlives the client ends when the client's switch finishes
    (after a failure, once its fibers have ended): with [Cancelled] if its
    request was not handed to the helper or may be retried (an idempotent
    method or an idempotency key; such a request may still have been
    delivered), otherwise with [Outcome_unknown] (E10).
    On every path, and at the phase deadline or refusal itself rather than at
    the total deadline, the helper is killed and reaped before [call] returns
    or raises, and the slots are released. Errors carry only fixed codes: no
    path, header value, credential or body byte. *)

type observer = { spawned : int -> unit; profile : Status_record.profile -> unit; finished : int -> unit }

(** [spawned pid] runs after each helper spawn, [profile] after each
    [PROFILE_OK], and [finished pid] once that helper has been killed (if
    still running) and reaped. *)
val silent : observer

type t

(** The limits that a call waits for on a clock and that a double lets pass by
    name. The connect and handshake limits are the helper's. *)
type limit = Resolve | Idle | Total

(** What one call uses from outside the engine (outbound-03): the environment,
    with its clocks and its process manager; the resolver; [backoff], the wait of
    so many seconds before a retry; [draw], the jitter of that wait
    ({!Policy.retry}'s [random]); [limiting], which gets the clock of [env] and
    gives the one on which the call waits for that limit, so that the wait itself
    says what it is for; and [connecting], which is told the endpoint and
    the request of each connection. It is told after the last check
    ({b Expiry} above), immediately before the helper is started, in the
    domain of the call, but not in its fiber: a call that is refused earlier
    tells nothing. It must not raise or wait. If it raises all the same, no
    helper is started, the slots are given back and the exception leaves
    [call], except that an [Eio.Io] or a [Unix.Unix_error] is taken for a helper
    that cannot be started ([Helper_broken]). [limiting] is called in a fiber of
    the call at the beginning of each such wait and must not raise or wait either.
    If it raises all the same, the slots are given back, a helper that runs is
    ended, and the exception leaves [call], except that an [Eio.Io] for the idle
    limit is taken for a broken helper ([Helper_broken]). *)
type world = {
  env : Eio_unix.Stdenv.base; resolver : Resolver.t; backoff : float -> unit; draw : int -> int;
  limiting : limit -> Eio.Time.Mono.ty Eio.Std.r -> Eio.Time.Mono.ty Eio.Std.r;
  connecting : Endpoint.t -> Request.Recorded.t -> unit }

(** [create ~sw env ~environment ~registry ~material ~executable ~resolver
    ~max_helpers ()] is an open client; it is closed when [sw] finishes.
    [executable] is the startup snapshot ([None]: every call is
    [Endpoint_disabled Helper_refused]). [max_helpers] is the process-wide cap
    on running helpers (spec S5): the first [create] in the process fixes
    it, and [create] raises [Invalid_argument] for a value outside 1..256 or
    different from the fixed one.

    [world] is for test doubles only. It is asked once in each call of a
    registered endpoint, which then uses nothing of [env] and [resolver]. An
    exception that it raises leaves [call] before anything is taken. By
    default every call uses these two, a backoff that sleeps on the monotonic
    clock of [env], a random jitter, a [limiting] that gives back the clock that it
    gets, and a [connecting] that does nothing. *)
val create : sw:Eio.Switch.t -> Eio_unix.Stdenv.base -> environment:Framework_core.Configuration.environment ->
  registry:Registry.t -> material:(string -> Material.state) -> executable:string option ->
  resolver:Resolver.t -> max_helpers:int -> ?observer:observer ->
  ?world:(unit -> world) -> unit -> t

(** [close t] makes every later [call] fail with [Cancelled]; a call already
    running starts no further attempt or hop. *)
val close : t -> unit

val call : t -> Scope.t -> Endpoint.t -> Request.t -> (Response.t, Error.t) result

(** The number of helpers running in the process (all clients). *)
val helpers_running : t -> int

(** The number of per-endpoint slots that calls of [t] hold. *)
val slots_held : t -> int
