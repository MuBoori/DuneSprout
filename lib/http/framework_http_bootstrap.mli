type start_error = Production_listener_disabled | Invalid_environment | Invalid_limits

val run : sw:Eio.Switch.t -> net:_ Eio.Net.t -> clock:_ Eio.Time.Mono.t ->
  ?port:int -> ?request_timeout:float -> ?max_body_bytes:int ->
  ?max_header_bytes:int -> ?max_connections:int -> ?keep_alive:bool ->
  ?trace_random:_ Eio.Flow.source -> ?log_sink:Framework_core.Scoped_log.Adapter.sink ->
  ?on_listening:(int -> unit) -> Framework_http.Http.t -> (unit, start_error) result
(** Development HTTP/1.1 transport on loopback. The default serves one request
    per connection. [keep_alive] enables up to 16 sequential requests, with a
    two-second idle limit between responses. Each request has its own scope
    and deadline. Buffered pipeline requests execute in wire order.
    Supply the reviewed OS entropy source [Eio.Stdenv.secure_random env] as
    [trace_random] to generate a fresh trace for each request.
    [log_sink] enables request lifecycle logs and the scoped logger.
    The request deadline covers parsing/handling/writing cooperatively.
    Non-yielding CPU work and blocking native calls require separate isolation.
    Production deployment requires a qualified reverse proxy and further gates. *)

type validated_listener
val validate : clock:_ Eio.Time.Mono.t ->
  ?port:int -> ?request_timeout:float -> ?max_body_bytes:int ->
  ?max_header_bytes:int -> ?max_connections:int -> ?keep_alive:bool -> unit ->
  (validated_listener, start_error) result
val run_validated : sw:Eio.Switch.t -> net:_ Eio.Net.t ->
  ?trace_random:_ Eio.Flow.source -> ?log_sink:Framework_core.Scoped_log.Adapter.sink ->
  ?on_listening:(int -> unit) -> validated_listener -> Framework_http.Http.t ->
  (unit, start_error) result

(** Opt-in two-domain runtime for a reviewed POSIX bootstrap. *)
module Multicore : sig
  type worker = First | Second
  type stdenv = <
    net : [`Generic] Eio.Net.ty Eio.Resource.t;
    clock : float Eio.Time.clock_ty Eio.Resource.t;
    mono_clock : Eio.Time.Mono.ty Eio.Resource.t
  >
  type context
  val worker : context -> worker
  val stdenv : context -> stdenv
  val domain_manager : context -> Eio.Domain_manager.ty Eio.Domain_manager.t

  type application
  val application : ?log_sink:Framework_core.Scoped_log.Adapter.sink ->
    Framework_http.Http.t -> application

  type error =
    | Unsupported_backend | Invalid_domain_budget | Application_unavailable | Invalid_environment

  (** Call only from reviewed bootstrap with the genuine POSIX [Eio_main]
      environment. [with_app] runs once on each worker. Build its registry,
      providers and callback sink inside that domain. A bounded log buffer can
      be shared. A foreign registry, endpoint, route or callback sink returns
      [Application_unavailable] before binding. Invoke the supplied
      serve function once inside their lifetime. Never capture a live pool,
      request scope or arbitrary shared mutable state in the factory.
      Context access and the serve function reject foreign domains. Invoke
      serve synchronously in the factory fiber.
      Both factories enter serving before the listener binds. [stop] seals
      admission, cancels accept/idle waits, and lets already admitted requests
      drain on their owning domains with their existing cooperative deadlines.
      Cancellation cancels all worker scopes and joins cleanup.
      [validated] must allow at least two concurrent connections. *)
  val run : env:Eio_unix.Stdenv.base -> stop:unit Eio.Promise.t ->
    ?on_listening:(int -> unit) -> validated_listener ->
    with_app:(context -> (application -> unit) -> (unit, unit) result) -> (unit, error) result
end

module Domains : sig
  type t

  (** Counts outside 1–4 return [Invalid_limits]. *)
  val of_int : int -> (t, start_error) result
  val count : t -> int
end

module Worker : sig
  type t
  val index : t -> int
  val count : t -> int
end

type worker_error = Invalid_worker | Worker_startup_failed | Manifest_mismatch
exception Worker_refused of worker_error

(** One to four serving domains, initialized in zero-based index order. Use
    the genuine OS environment from [Eio_main.run] for its network, domain
    manager and secure random source. The validated monotonic clock must also
    be suitable for use across domains.

    Build the registry, endpoints, routes, optional sink and mutable services
    locally. A bounded log buffer may be shared across domains. Call the
    supplied continuation directly inside the factory's
    resource brackets. It blocks until shutdown. An invalid, repeated or
    retained call raises [Worker_refused Invalid_worker]. Equal manifests
    precede the single listening callback and shared connection admission.
    Cancellation and fatal exceptions propagate after all workers drain. *)
val run_workers_validated : sw:Eio.Switch.t ->
  env:< net : _ Eio.Net.t; domain_mgr : _ Eio.Domain_manager.t; secure_random : _ Eio.Flow.source; .. > ->
  domains:Domains.t -> ?on_listening:(int -> unit) -> validated_listener ->
  with_worker:(Worker.t -> (?log_sink:Framework_core.Scoped_log.Adapter.sink -> Framework_http.Http.t -> unit) -> unit) ->
  (unit, worker_error) result


(** Load a reviewed frontend build before opening the listener. Requests can
    select only registered paths and never read from the filesystem. *)
module Assets : sig
  type t
  type error = Missing_manifest | Invalid_manifest | Stale_manifest | Missing_asset | Invalid_artifact | Bundle_too_large

  (** A bundle consists of [.vite/manifest.json] and its declared files inside
      the configured directory. Keep the reviewed tree and its configured
      parent path stable until loading finishes. Files are snapshotted with a
      512 KiB per-file bound and a 4 MiB aggregate bound. *)
  val load : root:_ Eio.Path.t -> mode:Framework_view.Asset_manifest.mode ->
    ?static:string list -> unit -> (t, error) result

  (** Snapshot only reviewed files beneath [static/], without a manifest. *)
  val load_static : root:_ Eio.Path.t -> string list -> (t, error) result

  (** Offline declaration-only routes. They use the same manifest and path
      validation as [load_static] and always answer 503 if dispatched. *)
  val static_routes_for_inspect : string list -> (Framework_http.Http.route list, error) result

  val manifest : t -> Framework_view.Asset_manifest.t

  (** Bind fresh GET and HEAD routes to the snapshot on the calling domain. *)
  val routes : t -> Framework_http.Http.route list

  (** Opt-in reviewed module page. A page that contains a local module can
      connect to its own origin. Ordinary HTML and classified forms keep
      their existing browser security policies. *)
  val frontend_page : Framework_view.View.document -> Framework_http.Http.response
end

(** Ordered provider composition for reviewed application bootstrap. *)
module Lifecycle : sig
  type error = Duplicate_provider of string | Unavailable_provider of string | Cleanup_failed of string
  type 'a provider

  val return : 'a -> 'a provider
  val bind : 'a provider -> ('a -> 'b provider) -> 'b provider

  (** Only a successful acquisition registers [release]. Use the supplied
      switch to own resources or fibers created during acquisition itself.
      Provider names are checked and must be distinct within a run. *)
  val resource : name:string ->
    acquire:(sw:Eio.Switch.t -> ('a,unit) result) -> release:('a -> unit) -> 'a provider

  (** Boot providers in dependency order and release them in reverse order.
      A startup refusal cancels and joins children before returning the error.
      An ordinary cleanup failure after normal use reports the first failed provider and
      the remaining releases still run. Startup refusal takes precedence.
      Unexpected exceptions in acquisition or use and cancellation propagate
      after cleanup. Fatal release errors propagate with their available
      originating trace, including through finalizers and Eio aggregates. *)
  val run : 'a provider -> ('a -> 'b) -> ('b,error) result

  module Graph : Framework_core.Provider_plan.Graph
    with type switch = Eio.Switch.t and type 'a provider = 'a provider

  (** Bind a fresh provider to a successfully prepared request. Construction
      has no startup effects. Service access is revoked before provider drain.
      A provider refusal produces a generic HTTP 503 response. *)
  val route : ('guard,'input) Framework_http.Http.endpoint ->
    provider:('request -> 'output) provider ->
    (('request,'output) Framework_http.Http.request_service -> 'guard -> 'input -> Framework_http.Http.response) ->
    Framework_http.Http.route
end
