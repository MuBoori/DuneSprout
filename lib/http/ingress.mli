type t
type listener_origin = Browser_origin.t
val make : meth:string -> target:string -> headers:(string * string) list ->
  body:string -> peer:Eio.Net.Sockaddr.stream -> t

(** Reviewed transport with a kernel-observed peer and no browser origin. *)
val make_connected : meth:string -> target:string -> headers:(string * string) list ->
  body:string -> peer:Eio.Net.Sockaddr.stream -> t
val connected_peer : t -> Eio.Net.Sockaddr.stream option
val bound_origin : t -> listener_origin option
val origin_name : listener_origin -> string
val meth : t -> string
val target : t -> string
val language_preferences : t -> Framework_core.Translation.preferences
val request_query : t -> string option
val peer : t -> Eio.Net.Sockaddr.stream
val form : t -> ((string * string) list, string) result

val loopback_origin : Eio.Net.Sockaddr.stream -> listener_origin option
val make_bound : origin:listener_origin -> meth:string -> target:string ->
  headers:(string * string) list -> body:string -> peer:Eio.Net.Sockaddr.stream -> t
val make_bound_multipart : origin:listener_origin -> meth:string -> target:string ->
  headers:(string * string) list -> peer:Eio.Net.Sockaddr.stream -> policy:Framework_core.Multipart.policy ->
  read:((string -> unit) -> unit) -> t
(** The listener's reader supplies slices of one verified HTTP body and
    returns only at its exact framing boundary. No body reader is retained. *)

val matching_origin : t -> bool
val admitted_listener : Scope.t -> t -> listener_origin option

type browser_input
type cookie_field = Absent | One of string | Multiple
type form_error = Over_limit | Bad_media | Malformed | Too_many_fields
val accepts_json_api : t -> bool
val error_media : t -> Http_error.representation

(** Weakly compare a bounded condition to the public snapshot's opaque tag.
    Malformed conditions and absent validators leave the normal response due. *)
val asset_not_modified : t -> tag:string -> bool
val with_browser_input : ?json_api:bool -> Scope.t -> t -> (browser_input -> 'a) -> 'a
type browser_method = Read_get | Same_origin_post | Other
val browser_method : browser_input -> browser_method
val browser_profile : browser_input -> Browser_origin.profile
val read_query : browser_input -> string option
val json_api_acceptable : browser_input -> bool option
val cookie_field : browser_input -> cookie_field
val direct_peer : browser_input -> Eio.Net.Sockaddr.stream

(** A single bounded language-preference header from the live input scope. *)
val accept_language : browser_input -> string option

val urlencoded : browser_input -> max_bytes:int -> max_fields:int ->
  ((string * string) list, form_error) result
(** Consume the body once during preparation. Caps are inclusive and range from
    zero to 65,536 bytes and 64 fields. Invalid caps raise [Invalid_argument]. *)

type json_error = Wrong_method | Wrong_media | Invalid_json of Framework_core.Structured_json.error
val json_media : browser_input -> bool
val json : browser_input -> limits:Framework_core.Structured_json.limits -> 'a Framework_core.Structured_json.t ->
  ('a,json_error) result
(** Consume the same body slot as [urlencoded]. Requires a live preparation
    scope, same-origin POST and exactly one supported JSON media type.
    Account credentials and a submitted CSRF token require separate verification. *)

type multipart_error = Multipart_wrong_method | Multipart_invalid of Framework_core.Multipart.error
val multipart : browser_input -> Framework_core.Multipart.policy ->
  (string * Framework_core.Multipart.upload, multipart_error) result
(** Consume the same bounded body slot during a same-origin POST. *)
