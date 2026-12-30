(** A test double of the outbound client (outbound-03). Ordinary application
    code cannot name this module (policy root [Framework_outbound_fake]), and no
    production executable links it. Those two controls keep a double out of
    production. The check of [FRAMEWORK_ENV] below only guards against mistakes.

    The application gets the production type of a client, on the production
    engine: admission, scopes, slots, addresses, redirects, retries, the response
    parser and the rules of delivery are the real ones. Only what is outside the
    engine is played: the lookup of a name, and the TLS helper of each connection.
    Nothing is started, resolved or connected to.

    So a fault is named by what happens outside, and the engine derives the
    error: [Silent_before_response] is [Timeout Idle] for a GET and
    [Outcome_unknown] for a POST without an idempotency key.

    {b Time.} Each call has a clock of its own that stands still. It moves only
    when a step or a lookup says that a limit passes, and by the length of a
    backoff, which is always the longest that the policy allows. No limit is
    waited for. The wall clock, which only decides whether a grant has expired,
    is the real one. [handshake_ms] and every other measured time mean nothing.

    {b Limits.} A test can pass here and the call fail in production, because of
    the TLS profile, the name or the trust material, DNS, an address that the
    network refuses, the length of a real backoff, or real time. No result of a
    double is evidence that a request was delivered. *)

type client = Framework_outbound_internal.Client.t

(** {2 Steps} *)

(** What one connection of one endpoint gets: an attempt or a redirect hop, not a
    call. A GET that is refused once and then answered takes two steps, and a
    redirect that is followed takes a step of the endpoint that it leads to.
    Steps of one endpoint are taken in the order of the list, and calls that run
    at the same time take them in the order in which they connect, so such a test
    should give them equal steps. Nothing is matched on the method or the path:
    the records say what was asked. *)
type step

(** A complete response and a clean end. [Content-Length] is written when the
    status and the method allow a body. For HEAD, 204 and 304 no body and no
    [Content-Length] is sent. The body may exceed the endpoint's cap, which the
    engine then refuses. *)
val respond : ?headers:(string * string) list -> ?body:string -> status:int ->
  Framework_outbound_internal.Endpoint.t -> step

(** These bytes as they are, then a clean end. Whatever a step sends, the native
    helper's cap on a response holds here too: beyond 65 MiB on the wire, which
    only the largest [max_response_body] can reach, the connection ends as a
    failure of the helper ([Malformed_response]). *)
val raw : string -> Framework_outbound_internal.Endpoint.t -> step

type fault =
  | Connect_fails                (** refused, or not to be reached *)
  | Connect_times_out
  | Handshake_times_out
  | Tls_refuses of Framework_outbound_internal.Status_record.reason
      (** [Root_validity] and [Crl_stale] give [Endpoint_disabled], as in production *)
  | Helper_breaks_before_request
  | Helper_breaks_after_request
  | Ends_before_response         (** retried when the request may be *)
  | Silent_before_response
  | Silent_after of string
      (** these response bytes, then silence, also after a whole response: the
          engine waits for the end of the connection *)
  | Ends_uncleanly_after of string  (** at least one byte; {!Ends_before_response} is the step for none *)
  | Drips                        (** a body that goes on until the total limit *)

val fail : fault -> Framework_outbound_internal.Endpoint.t -> step

(** {2 Lookups} *)

type lookup =
  | Addresses of string list
      (** at least one, as {!Framework_outbound_internal.Endpoint.parse_address} reads them; the
          endpoint's class judges them *)
  | Lookup_fails
  | Lookup_hangs
      (** until the resolve limit, or the total limit when that is earlier or equal. When
          its caller has given up it hangs until the scope ends, and counts among the
          lookups of the process until then. *)

(** {2 Records} *)

(** One connection, noted when its helper is started: a call that is refused
    before that leaves none. The request is held so that a structural dump shows
    nothing of it. The target, the plain headers and the body are the caller's
    data and may be private: do not print what these functions return. *)
type call

(** The name of the endpoint. *)
val name : call -> string

val meth : call -> Framework_outbound_internal.Endpoint.meth

(** The path and the query, as sent. *)
val target : call -> string

(** Whether an idempotency key was sent. The key is not kept. *)
val keyed : call -> bool

(** The value of a [Secret] header is not kept: nothing returns it. *)
type value = Framework_outbound_internal.Request.Recorded.value = Plain of string | Redacted

(** The caller's headers as sent, lower-case names in their order. Headers that
    the framework writes itself are not among them, nor are secret ones after a
    redirect to another origin, which the engine drops. *)
val headers : call -> (string * value) list

val body : call -> string

(** The endpoint, the method and the header names, and of the rest only sizes. *)
val pp_call : Format.formatter -> call -> unit

(** {2 The scope} *)

type error =
  | Not_test_environment
      (** [FRAMEWORK_ENV] is not [test]; as in the bootstrap, unset is production *)
  | Invalid_script
      (** more than 256 steps; an endpoint, also in [lookups] or [disabled], that is
          not a registered value; a status outside 200 to 599; a header of
          {!respond} that is [Content-Length] or [Transfer-Encoding] or cannot be
          one header line; a body for 204 or 304; an empty [Ends_uncleanly_after];
          no address or an unreadable one; two different [lookups] for one host or
          two different reasons for one endpoint *)
  | Unexpected_call of string
      (** the endpoint of the first connection that found no step *)
  | Steps_left of string list
      (** the endpoint of each step that no connection took, in the order of the steps *)

(** [with_client env registry steps run] gives [run] a client and returns what it
    returned with the connections in the order in which they were made. The first
    two errors come before [run] is called, and the others when it has returned,
    [Unexpected_call] first. Its result is not returned with an error.

    - A connection without a step is answered as a helper that broke
      ([Helper_broken]), and noted.
    - An exception or a cancellation of [run] leaves unchanged. It can be the
      consequence of an unexpected call: a test that fails on [Helper_broken]
      should look for one.
    - [lookups] are by host, because the engine asks once for each host in a call:
      an entry holds for every endpoint with its host. Without one, a lookup gives
      an address that the endpoints of the host commonly admit, out of a few that
      are tried. When none of these suits all of them, as for an [External] and an
      [Internal] endpoint of one host, it is one for the first endpoint of the host
      and port, and a call to another can end as [Address_refused]: give the
      addresses of such a host in [lookups].
    - [disabled] endpoints are so from the start, for that reason.
    - However [run] ends, the client is closed: a later call is [Cancelled], and
      one that still runs in another fiber ends as with a real client. Neither a
      hanging lookup nor a silent step keeps the scope open.
    - Like a real client, this one is used in one domain. The caps of the process
      are those of a client with default settings, so one process cannot also have
      a client with others ([Invalid_argument]).
    - An exception inside the double itself, in the start of a helper, a step or a
      lookup, leaves [with_client] when [run] has returned, also when [run] caught
      it or saw an error of the client instead. If [run] itself raises, for example
      because it asserts on that error, its exception leaves and the fault of the
      double is not shown. The usual cause of such a fault is that no
      descriptor is left. With 8 free ones a call has enough. When the engine has
      too few for itself, before it starts a helper, the call is [Helper_broken],
      as a real one. That is noted nowhere: the call leaves no record, and its step
      is left for a later one. So a scope whose [run] tries again, or whose script
      has no step for it, can still end [Ok]. *)
val with_client : Eio_unix.Stdenv.base ->
  ?lookups:(Framework_outbound_internal.Endpoint.t * lookup) list ->
  ?disabled:(Framework_outbound_internal.Endpoint.t * Framework_outbound_internal.Error.disabled_reason) list ->
  Framework_outbound_internal.Registry.t -> step list -> (client -> 'a) -> ('a * call list, error) result
