(** Expiring bearer links for explicitly declared local read-only endpoints. *)
type error = Framework_signed_url_internal.error = Refused
type origin = Framework_signed_url_internal.origin
type 'purpose issuer = 'purpose Framework_signed_url_internal.issuer
type 'purpose verifier = 'purpose Framework_signed_url_internal.verifier
type ('purpose,'input) endpoint = ('purpose,'input) Framework_signed_url_internal.endpoint

(** Canonical numeric IPv4 loopback origin of a configured listener. *)
val loopback_origin : port:int -> (origin,error) result

(** [clock] supplies trusted epoch seconds. Each capability fails closed on a
    backward clock observation. Issuers and verifiers must share the reviewed
    audience, purpose and origin. *)
val issuer : runtime:Framework_crypto.runtime -> purpose:'p Framework_crypto.purpose ->
  audience:string -> origin:origin -> clock:(unit -> int64) ->
  'p Framework_crypto.Signing.private_key -> ('p issuer,error) result

(** One to eight reviewed public keys with distinct IDs. Only the key named
    by the signed URL is considered. Rebuild without an ID to stop accepting
    links issued with that key. *)
val verifier : runtime:Framework_crypto.runtime -> purpose:'p Framework_crypto.purpose ->
  audience:string -> origin:origin -> clock:(unit -> int64) ->
  'p Framework_crypto.Signing.public_key list -> ('p verifier,error) result

val get : purpose:'p Framework_crypto.purpose -> name:string -> path:Framework_core.Safe_url.t ->
  (('p,unit) endpoint,error) result
val numeric_get : purpose:'p Framework_crypto.purpose -> name:string -> prefix:Framework_core.Safe_url.t ->
  parameter:string -> (('p,Framework_http.Http.Numeric_id.t) endpoint,error) result
val slug_get : purpose:'p Framework_crypto.purpose -> name:string -> prefix:Framework_core.Safe_url.t ->
  parameter:string -> (('p,Framework_http.Http.Slug.t) endpoint,error) result

(** Issue a relative URL for this named endpoint and its typed parameter value.
    The expiry is exclusive. [expires_in] must be between 1 and 900 seconds. *)
val issue : 'p issuer -> ('p,'input) endpoint -> expires_in:int -> 'input ->
  (Framework_core.Safe_url.t,error) result

(** A handler can receive the typed input only after checking method, effective
    listener origin, exact path, signature, key ID and time window. Refusals
    are redacted. Valid links can be reused until expiry. *)
val route : 'p verifier -> ('p,'input) endpoint -> ('input -> Framework_http.Http.response) ->
  Framework_http.Http.route

(** Single-use declarations, published with the policy [signed_url_once].
    [route] does not accept them; they are served only by the reviewed
    single-use package. *)
type ('purpose,'input) once_endpoint = ('purpose,'input) Framework_signed_url_internal.once_endpoint
val once_get : purpose:'p Framework_crypto.purpose -> name:string -> path:Framework_core.Safe_url.t ->
  (('p,unit) once_endpoint,error) result
val once_numeric_get : purpose:'p Framework_crypto.purpose -> name:string -> prefix:Framework_core.Safe_url.t ->
  parameter:string -> (('p,Framework_http.Http.Numeric_id.t) once_endpoint,error) result
val once_slug_get : purpose:'p Framework_crypto.purpose -> name:string -> prefix:Framework_core.Safe_url.t ->
  parameter:string -> (('p,Framework_http.Http.Slug.t) once_endpoint,error) result

(** Issue a single-use [v=2] link with a fresh 256-bit identifier. The expiry is
    exclusive; [expires_in] must be between 1 and 900 seconds. *)
val issue_once : 'p issuer -> ('p,'input) once_endpoint -> expires_in:int -> 'input ->
  (Framework_core.Safe_url.t,error) result
