(** Typed outbound request, admission against an endpoint, and the HTTP/1.1
    wire writer. Credential header values are held as [secret]: nothing but
    [wire] ever returns their bytes, and [pp_secret] always prints
    [<redacted>]. A secret is compared and hashed by identity only:
    polymorphic [compare], [=] and [Hashtbl.hash] never depend on its bytes.

    Admission refuses, as [Path_refused], a path segment that is empty or
    whose decoded text before its first [;] is empty or made only of dots
    and spaces ([.], [..], [...], [..%20], in any percent-encoding), that
    decodes to [/], [\\], a control or DEL, to bytes that are not valid
    UTF-8 (overlong forms, surrogates, above U+10FFFF), to text that still
    holds a valid [%XX] or [%uXXXX] escape, or to a Unicode dot, slash or
    backslash look-alike (U+2024, U+2025, U+2026, U+FE52, U+FF0E, U+2215,
    U+2044, U+FF0F, U+29F5, U+FE68, U+FF3C). Other non-ASCII text is
    allowed. Query keys and values are raw data that the writer
    percent-encodes, so they are not decoded or checked for escapes.

    Header names are checked lowercased with [_] read as [-]. Admission
    refuses, as [Header_refused], framework-owned, hop-by-hop, [Proxy-*],
    [Forwarded], [Via] and [X-Forwarded*] names, method-override
    ([X-HTTP-Method-Override], [X-HTTP-Method], [X-Method-Override]),
    URL-rewrite ([X-Original-URL], [X-Rewrite-URL]), host-override
    ([X-Original-Host], [X-Host], [X-Forwarded-Server]) and client-IP
    ([X-Real-IP], [True-Client-IP], [X-Client-IP], [X-Originating-IP],
    [CF-Connecting-IP], [Client-IP]) names, a credential name with a
    [Plain] value, and two names that normalise alike. *)
type secret
val secret : string -> secret option             (* 1..8192 bytes, no controls other than HTAB, no DEL *)
val pp_secret : Format.formatter -> secret -> unit  (* always "<redacted>" *)
type header_value = Plain of string | Secret of secret
type t
val make : meth:Endpoint.meth -> path:string -> ?query:(string * string) list ->
  ?headers:(string * header_value) list -> ?body:string -> ?idempotency_key:string -> unit -> t
type refusal = Method_not_allowed | Path_refused | Header_refused | Body_too_large
type admitted
val admit : Endpoint.t -> t -> (admitted, refusal) result

(** [redirect admitted ~target ~path ~query ~status] rewrites [admitted] for
    a redirect with [status] to [path] and [query] at [target]. 303 becomes a
    GET without a body (HEAD stays HEAD) and without the content headers
    ([Content-*]); every other status keeps the method, the body and all
    headers. The other headers and the idempotency key are always kept; the
    engine drops secret values with [wire ~drop_credentials]. The result has passed
    [target]'s own admission, by the same checks as [admit]: method, path
    below its prefix, query (as decoded pairs; it is sent as received),
    headers and body size. *)
val redirect : admitted -> target:Endpoint.t -> path:string -> query:string option -> status:int ->
  (admitted, refusal) result

(** Whether [redirect] with [status] keeps a non-empty body. *)
val redirect_has_body : admitted -> status:int -> bool
val meth : admitted -> Endpoint.meth
val endpoint : admitted -> Endpoint.t
val retry_eligible : admitted -> bool           (* idempotent method or idempotency key *)
val wire : admitted -> drop_credentials:bool -> string

(** What a test double learns of a request (outbound-03), without one byte of
    a secret or of the idempotency key. The body is behind an object, so a
    structural dump does not show it. *)
module Recorded : sig
  type value = Plain of string | Redacted
  type t
  val meth : t -> Endpoint.meth
  val target : t -> string                      (* path and query, as sent *)

  (** The caller's headers as sent: lower-case names, in their order, without
      those that the framework writes itself. *)
  val headers : t -> (string * value) list
  val keyed : t -> bool                         (* whether an idempotency key is sent *)
  val body : t -> string
end

(** [recorded admitted ~drop_credentials] describes [wire admitted
    ~drop_credentials]. A [Secret] header is [Redacted], whatever its name, and
    absent when [wire] drops it. *)
val recorded : admitted -> drop_credentials:bool -> Recorded.t
