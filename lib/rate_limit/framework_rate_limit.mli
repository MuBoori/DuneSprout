(** Reviewed composition for fixed-window public-route admission via PostgreSQL. *)
type policy = Framework_http.Http.rate_limit
type store

(** A stable ASCII policy name of at most 48 bytes, one to 1,000,000 requests
    per direct IPv4 peer and a fixed epoch-aligned window of 1 to 3,600 seconds. *)
val policy : name:string -> limit:int -> window_seconds:int ->
  (policy, Framework_http.Http.declaration_error) result

(** Generate optional typed migration actions for one store of 1 to 1,000
    aggregate buckets and up to 32 distinct policy names. *)
val schema : capacity:int -> policies:policy list ->
  (Framework_db.Schema.action list * Framework_db.Schema.action list, Framework_db.Error.t) result

(** The URI must name the dedicated [framework_public_limiter] private
    runtime login. The callback owns the only live store binding. *)
val with_postgres : stdenv:Caqti_eio.stdenv -> uri:string -> capacity:int ->
  (store -> ('a, Framework_db.Error.t) result) -> ('a, Framework_db.Error.t) result

(** Declare admission before the ordinary handler. [None] supports offline
    discovery and refuses live requests. Requires the listener's bound
    direct IPv4 peer. Forwarded headers do not participate. *)
val public_get : store:store option -> policy:policy -> name:string ->
  path:Framework_core.Safe_url.t -> reason:string ->
  ((unit, unit) Framework_http.Http.endpoint, Framework_http.Http.declaration_error) result

(** Trusted composition for a separately provisioned verified-account store.
    Wire [admit] only through the account service's verified read grant. *)
module Account : sig
  type store
  val policy : name:string -> limit:int -> window_seconds:int ->
    (policy, Framework_http.Http.declaration_error) result
  val schema : capacity:int -> policies:policy list ->
    (Framework_db.Schema.action list * Framework_db.Schema.action list, Framework_db.Error.t) result
  val with_postgres : stdenv:Caqti_eio.stdenv -> uri:string -> capacity:int ->
    (store -> ('a, Framework_db.Error.t) result) -> ('a, Framework_db.Error.t) result

  (** A store for a different database binding refuses admission before any
      quota reservation. *)
  val admit : store option -> policy -> account_authority:Framework_db.Postgres.database_authority ->
    account_id:int64 ->
    (unit, Framework_http_internal.Reply.terminal_denial) result
end

(** An independent tenant quota store. The key is supplied only by a live
    shared-tenant membership and binds the deployment UUID and local ID. *)
module Tenant : sig
  type store
  val policy : name:string -> limit:int -> window_seconds:int ->
    (policy, Framework_http.Http.declaration_error) result
  val schema : capacity:int -> policies:policy list ->
    (Framework_db.Schema.action list * Framework_db.Schema.action list, Framework_db.Error.t) result
  val with_postgres : stdenv:Caqti_eio.stdenv -> uri:string -> capacity:int ->
    (store -> ('a, Framework_db.Error.t) result) -> ('a, Framework_db.Error.t) result
  val admit : store option -> policy -> Framework_db.Postgres.Shared_tenant.quota_identity ->
    (unit, Framework_http_internal.Reply.terminal_denial) result
end
