(** Typed, endpoint-scoped post-quantum HTTPS client (outbound-01, partial).
    There is no URL-string API: every call names a compiled, explicitly
    registered endpoint.

    The submodules are explicit signatures re-exporting the restricted
    [Framework_outbound_internal] types, not module aliases: ordinary code
    names only [Framework_outbound], and the policy checker never sees a
    path into the restricted engine. *)
module Endpoint : sig
  type meth = Framework_outbound_internal.Endpoint.meth =
    | Get | Head | Post | Put | Patch | Delete | Options
  val method_label : meth -> string
  val idempotent_method : meth -> bool
  type range = Framework_outbound_internal.Endpoint.range
  val parse_address : string -> string option
  val range : string -> range option
  val range_label : range -> string
  val contains : range -> string -> bool
  type endpoint_class = Framework_outbound_internal.Endpoint.endpoint_class =
    | External | Internal of range list
  type limits = Framework_outbound_internal.Endpoint.limits = {
    max_request_body : int; max_response_head : int; max_response_headers : int; max_response_body : int }
  type timeouts = Framework_outbound_internal.Endpoint.timeouts = {
    resolve_ms : int; connect_ms : int; handshake_ms : int; idle_ms : int; total_ms : int }
  type redirect_policy = Framework_outbound_internal.Endpoint.redirect_policy =
    | Refuse_redirects | Follow_declared of { max_hops : int }
  type retry_policy = Framework_outbound_internal.Endpoint.retry_policy =
    | No_retries
    | Retry of { attempts : int; base_backoff_ms : int; max_backoff_ms : int; retry_statuses : int list }
  type declaration_error = Framework_outbound_internal.Endpoint.declaration_error =
    | Invalid_name | Invalid_host | Ip_literal_host | Invalid_port | Invalid_methods
    | Invalid_path_prefix | Invalid_credential_header | Invalid_limits | Invalid_timeouts
    | Invalid_redirect_policy | Invalid_retry_policy | Invalid_concurrency | Invalid_ranges
  type t = Framework_outbound_internal.Endpoint.t
  val normalize_host : string -> (string, declaration_error) result
  val declare : name:string -> endpoint_class:endpoint_class -> host:string -> port:int -> methods:meth list ->
    path_prefix:string -> ?credential_headers:string list -> limits:limits -> timeouts:timeouts ->
    ?redirects:redirect_policy -> ?retries:retry_policy -> max_concurrent:int -> unit -> (t, declaration_error) result
  val name : t -> string
  val endpoint_class : t -> endpoint_class
  val host : t -> string
  val port : t -> int
  val methods : t -> meth list
  val path_prefix : t -> string
  val credential_headers : t -> string list
  val limits : t -> limits
  val timeouts : t -> timeouts
  val redirects : t -> redirect_policy
  val retries : t -> retry_policy
  val max_concurrent : t -> int
end

module Registry : sig
  type t = Framework_outbound_internal.Registry.t
  type error = Framework_outbound_internal.Registry.error = Empty | Too_many | Duplicate_name
  val make : Endpoint.t list -> (t, error) result
  val endpoints : t -> Endpoint.t list
  val find : t -> string -> Endpoint.t option
  val registered : t -> Endpoint.t -> bool
  val manifest : t -> Yojson.Basic.t
end

(** Typed request values. Credential header values are [Secret]; nothing in
    this facade returns a secret's bytes, and [pp_secret] prints
    [<redacted>]. Admission and the wire writer stay in the restricted
    engine. *)
module Request : sig
  type secret = Framework_outbound_internal.Request.secret
  val secret : string -> secret option
  val pp_secret : Format.formatter -> secret -> unit
  type header_value = Framework_outbound_internal.Request.header_value = Plain of string | Secret of secret
  type t = Framework_outbound_internal.Request.t
  val make : meth:Endpoint.meth -> path:string -> ?query:(string * string) list ->
    ?headers:(string * header_value) list -> ?body:string -> ?idempotency_key:string -> unit -> t
end

(** The closed outbound error type: every value has one fixed code (see
    [code]); no text from the network, the operator's files or the helper
    ever reaches it.

    [Outcome_unknown]: a request that is neither idempotent nor has an
    idempotency key may have reached the server, and the call failed then or
    on a later redirect hop; it is never retried. [Redirect_refused] always
    means that the server answered with a complete redirect response, so the
    request was delivered. [Retry_exhausted] carries the last attempt's
    cause. *)
module Error : sig
  type disabled_reason = Framework_outbound_internal.Error.disabled_reason =
    | Not_configured | Trust_manifest_invalid | Root_unreadable | Root_algorithm | Root_invalid | Root_validity
    | Crl_unreadable | Crl_algorithm | Crl_signature | Crl_stale | Profile_unavailable | Helper_refused
  type phase = Framework_outbound_internal.Error.phase = Resolve | Connect | Handshake | Idle | Total
  type redirect_reason = Framework_outbound_internal.Error.redirect_reason =
    | Not_allowed | Undeclared_target | Hop_limit | Bad_status
  type address_category = Framework_outbound_internal.Address.category =
    | Loopback | Private | Link_local | Cgnat | Metadata | Multicast | Reserved | Unspecified
    | Documentation | Benchmarking | Unique_local | Outside_declared_range
  type tls_reason = Framework_outbound_internal.Status_record.reason =
    | Wrong_name | Untrusted_root | Issuer_algorithm | Rsa_or_classical | Version | Group | Cipher
    | Resumption | Early_data | Helper_failed | Revoked | Alpn | Peer_aborted | Root_validity | Crl_stale
  type t = Framework_outbound_internal.Error.t =
    | Endpoint_unknown | Endpoint_disabled of disabled_reason | Overloaded | Method_not_allowed | Path_refused
    | Header_refused | Body_too_large | Grant_required | Grant_refused | Resolve_failed
    | Address_refused of address_category | Connect_failed | Tls_refused of tls_reason | Helper_broken
    | Timeout of phase | Response_too_large | Malformed_response | Redirect_refused of redirect_reason
    | Retry_exhausted of t | Outcome_unknown | Cancelled
  val disabled_label : disabled_reason -> string
  val code : t -> string
end

(** A completed response. Header names are lower case; headers and body are
    untrusted data. [profile] is the helper's fixed record of the qualified
    TLS profile the connection used. [attempts] counts the attempts of the
    final hop and [redirects] the hops followed. *)
module Response : sig
  type profile = Framework_outbound_internal.Status_record.profile = {
    handshake_ms : int; wire_out : int; wire_in : int }
  type t = Framework_outbound_internal.Response.t = {
    status : int; headers : (string * string) list; body : string; profile : profile; attempts : int;
    redirects : int }
end

(** Run scopes. Ordinary code has only [ambient], which admits every endpoint
    in development and test and is [Grant_required] in production; reviewed
    command registries obtain granted scopes from a restricted library. *)
module Scope : sig
  type t = Framework_outbound_internal.Scope.t
  val ambient : t
end

(** A started client. Only the restricted bootstrap (production) and the
    test seam create one. *)
type client = Framework_outbound_internal.Client.t

(** [call client scope endpoint request] makes one HTTPS call to a registered
    endpoint through a reviewed helper process (see the engine's contract in
    [Framework_outbound_internal.Client]). Redirects are followed only between
    registered endpoints that declare it, and only idempotent or keyed
    requests are retried, if the endpoint declares retries; the endpoint's
    total deadline covers all of it.

    A followed 301, 302, 307 or 308 sends the request again, once per hop, also
    a request that is neither idempotent nor keyed: the server asked for it
    with a complete response. The body, the plain headers and the idempotency
    key go to the declared target, which may be another host; [Secret] header
    values do not leave the first host and port. A 303 becomes a GET without
    the body and the content headers. A body never goes from an [Internal]
    endpoint to an [External] one ([Redirect_refused Not_allowed]), and an
    [External] endpoint never redirects to an [Internal] one
    ([Redirect_refused Undeclared_target]). With redirects refused (the
    default), or refused by the endpoint that answered, every 3xx response
    except 304 is [Redirect_refused Not_allowed].

    Caller cancellation propagates as
    Eio cancellation, after the helper is killed and reaped. *)
val call : client -> Scope.t -> Endpoint.t -> Request.t -> (Response.t, Error.t) result
