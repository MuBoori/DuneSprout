(** Restricted signed-link codec and admission. Ordinary application code uses
    [Framework_signed_url]; only reviewed signed-link packages link this library. *)
type error = Refused
type origin
type 'purpose issuer
type 'purpose verifier
type ('purpose,'input) endpoint
type ('purpose,'input) once_endpoint

(** A screened single-use claim. It has no public constructor: only
    [route_once_with] produces one, after stateless verification. *)
type 'purpose claim

val loopback_origin : port:int -> (origin,error) result
val issuer : runtime:Framework_crypto.runtime -> purpose:'p Framework_crypto.purpose ->
  audience:string -> origin:origin -> clock:(unit -> int64) ->
  'p Framework_crypto.Signing.private_key -> ('p issuer,error) result
val verifier : runtime:Framework_crypto.runtime -> purpose:'p Framework_crypto.purpose ->
  audience:string -> origin:origin -> clock:(unit -> int64) ->
  'p Framework_crypto.Signing.public_key list -> ('p verifier,error) result
val get : purpose:'p Framework_crypto.purpose -> name:string -> path:Framework_core.Safe_url.t ->
  (('p,unit) endpoint,error) result
val numeric_get : purpose:'p Framework_crypto.purpose -> name:string -> prefix:Framework_core.Safe_url.t ->
  parameter:string -> (('p,Framework_http.Http.Numeric_id.t) endpoint,error) result
val slug_get : purpose:'p Framework_crypto.purpose -> name:string -> prefix:Framework_core.Safe_url.t ->
  parameter:string -> (('p,Framework_http.Http.Slug.t) endpoint,error) result
val issue : 'p issuer -> ('p,'i) endpoint -> expires_in:int -> 'i -> (Framework_core.Safe_url.t,error) result
val route : 'p verifier -> ('p,'i) endpoint -> ('i -> Framework_http.Http.response) -> Framework_http.Http.route

(** Single-use declarations are published with the policy [signed_url_once]. *)
val once_get : purpose:'p Framework_crypto.purpose -> name:string -> path:Framework_core.Safe_url.t ->
  (('p,unit) once_endpoint,error) result
val once_numeric_get : purpose:'p Framework_crypto.purpose -> name:string -> prefix:Framework_core.Safe_url.t ->
  parameter:string -> (('p,Framework_http.Http.Numeric_id.t) once_endpoint,error) result
val once_slug_get : purpose:'p Framework_crypto.purpose -> name:string -> prefix:Framework_core.Safe_url.t ->
  parameter:string -> (('p,Framework_http.Http.Slug.t) once_endpoint,error) result

(** Issue a [v=2] link with a fresh 256-bit identifier. *)
val issue_once : 'p issuer -> ('p,'i) once_endpoint -> expires_in:int -> 'i ->
  (Framework_core.Safe_url.t,error) result

val verifier_purpose_name : 'p verifier -> string

(** Digest of the claim's jti under its purpose, unpadded base64url (43 chars),
    and the link's exclusive expiry in epoch seconds. Runs crypto; call outside
    any database checkout. *)
val claim_digest : 'p claim -> (string * int64, error) result

(** Register a single-use route. [consume] runs after stateless screening
    succeeds and must return [Ok ()] only after a confirmed durable commit. *)
val route_once_with : 'p verifier -> ('p,'i) once_endpoint ->
  consume:('p claim -> (unit, Framework_http_internal.Contract.denial) result) ->
  ('i -> Framework_http.Http.response) -> Framework_http.Http.route

module Testing : sig
  (** The exact v1 signed message used by [issue] and [route]. *)
  val payload_v1 : audience:string -> origin:string -> name:string -> path:string ->
    key_id:string -> issued:int64 -> expires:int64 -> string

  (** The pure syntactic jti check applied by single-use screening: 43 unpadded
      base64url characters whose final character encodes zero trailing bits. *)
  val canonical_jti : string -> bool

  (** Issue a [v=2] link signing [jti] verbatim, without checking it, so tests can
      prove that screening refuses correctly signed non-canonical identifiers. *)
  val issue_once_with_jti : 'p issuer -> ('p,'i) once_endpoint -> expires_in:int -> jti:string -> 'i ->
    (Framework_core.Safe_url.t,error) result
end
