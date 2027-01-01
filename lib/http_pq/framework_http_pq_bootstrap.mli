(** Reviewed bootstrap for the optional mutual PQ transport. Both entry
    points listen on IPv4 loopback and emit at most one close-framed HTTP/1.1
    response per connection. *)

type configuration
type public_routes

type error =
  | Invalid_configuration | Invalid_environment | Production_disabled | Nonpublic_routes
  | Helper_refused | Credentials_refused | Bind_refused | Accept_refused
  | Peer_refused | Request_refused | Output_refused | Timed_out | Transport_refused
  | Cleanup_failed

val configuration : helper:string -> work_directory:string -> credentials:string ->
  dns_name:string -> port:int -> (configuration, error) result
(** Offline lexical validation. Zero requests an ephemeral port. The runtime
    verifies the installed helper and owner-only directories before binding. *)

val public_routes : Framework_http.Http.t -> (public_routes, error) result
(** Offline immutable admission for registries containing only ordinary public
    GET and HEAD bindings. Application code registers the routes normally. *)

val serve_one : Eio_unix.Stdenv.base -> configuration -> public_routes ->
  on_listening:(int -> unit) -> (unit, error) result
(** Requires explicit [development] or [test] in [FRAMEWORK_ENV]. The callback
    receives the actual bound port after native startup. The accept deadline
    is 2.5 seconds, followed by a single 2.5-second connection deadline. A
    bodyless request head may contain up to 4,096 bytes and 99 header fields.
    A complete response may contain up to 8,192 bytes. Cancellation propagates
    through the handler and releases the child and its pipes. Successful
    delivery includes framework-rendered HTTP errors. [Cleanup_failed] can occur
    after delivery. *)

val serve : Eio_unix.Stdenv.base -> configuration -> public_routes ->
  max_connections:int -> stop:unit Eio.Promise.t -> on_listening:(int -> unit) ->
  (unit, error) result
(** Requires explicit [development] or [test] in [FRAMEWORK_ENV]. Accepts
    successive connections at the actual port reported to [on_listening].
    [max_connections] is a cap on admitted peers and must be between one and
    eight inclusive. The kernel backlog is requested separately at that size.
    Each peer shares the one verified executable snapshot but has its own
    process, TLS verification, 2.5-second connection budget and request
    scope. Resolving [stop] closes admission and cancels active
    cooperative requests, then releases the listener, children and
    executable snapshot. *)

module Operator : sig
  type t
  type generation
  type transport_error = error
  type error =
    | Invalid_generation | Invalid_roster | Missing_floor | Floor_unconfirmed | Superseded | Unknown_generation
    | No_active_generation | Busy | Closed | Enrollment_mismatch | Transport of transport_error

  val generation : sequence:int64 -> credential_directory:string -> certificate_sha256:string ->
    client_key_sha256:string -> (generation, error) result
  (** Declare an independently reviewed generation. Pins are lowercase
      SHA-256 hexadecimal strings for the four-certificate seal and the
      enrolled client's DER SubjectPublicKeyInfo. *)

  type floor
  val retained_floor : directory:string -> authority:string -> minimum:int64 -> (floor, error) result
  (** Describe a separately provisioned operator directory. Bind an independent
      64-character lowercase hex deployment identifier and a trusted inclusive
      minimum. Reconcile the minimum outside the restored host after rollback. *)

  val initial_floor_record : floor -> dns_name:string -> approved:generation list ->
    (string, error) result
  (** Pure initial bytes for a fresh authority. Never recreate a lost journal
      from an old minimum. The ordered credential pins and DNS name are bound. *)

  val with_retained_operator : Eio_unix.Stdenv.base -> helper:string -> work_directory:string ->
    dns_name:string -> port:int -> floor:floor -> approved:generation list ->
    (t -> 'a) -> ('a, error) result
  (** Single-ingress loopback scope. Require one existing private revocations-v1
      file and hold its lock until shutdown. Sync retirement before publishing
      a higher generation or acknowledging revocation. Missing or inconsistent
      state refuses startup. [Floor_unconfirmed] seals admission and requires
      independent reconciliation before restarting. No production listener. *)

  val with_operator : Eio_unix.Stdenv.base -> helper:string -> work_directory:string ->
    dns_name:string -> port:int -> revoked_through:int64 option -> approved:generation list ->
    (t -> 'a) -> ('a, error) result
  (** Scope a verified executable and a roster of one to sixteen approvals.
      Sequences, directories, certificate seals and client keys must be distinct.
      Supply a trusted, externally persisted inclusive floor covering retired
      and revoked generations. Missing floor fails startup. This process keeps
      its own high-water and revocation state in memory. *)

  val activate : t -> sequence:int64 -> (unit, error) result
  (** Warm the candidate and publish it only if both enrollment pins match.
      Older handshakes and requests are cancelled and drained before return.
      Failed warmup preserves the active generation. *)

  val revoke : t -> through:int64 -> (unit, error) result
  (** Advance the inclusive revocation floor and wait for
      affected child and request cleanup. A cleanup failure seals the
      operator and returns [Transport Cleanup_failed]. Already authorized
      output and committed application effects may have been observed. *)

  val serve : t -> public_routes -> max_connections:int -> stop:unit Eio.Promise.t ->
    on_listening:(int -> unit) -> (unit, error) result
  (** Open the one listener of an operator with an activated generation.
      An empty active slot after revocation closes accepted sockets before
      TLS until a higher approved generation is activated. Management belongs
      to the operator's scheduler thread and stays outside its request scopes. *)

  val serve_enrolled : t -> (generation * public_routes) list ->
    max_connections:int -> stop:unit Eio.Promise.t -> on_listening:(int -> unit) ->
    (unit, error) result
  (** Like [serve], with a separate public read registry per enrollment.
      Supply each approved generation exactly once, in any order. A missing,
      duplicate or different generation (including either pin) returns
      [Invalid_roster] before binding. A request can reach only the registry
      of the generation verified by its helper. No shared fallback, browser
      origin, account authority or production listener is provided. *)
end
