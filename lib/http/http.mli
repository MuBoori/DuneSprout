type ('guard,'input) endpoint = ('guard,'input) Framework_http_internal.Contract.endpoint
module Numeric_id : sig
  type t = Framework_http_internal.Declaration.Numeric_id.t
  val of_int64 : int64 -> t option
  val to_int64 : t -> int64
  val max_bytes : int
end
module Slug : sig
  type t = Framework_http_internal.Declaration.Slug.t

  (** A canonical 1..64 byte segment of lowercase ASCII alphanumeric runs
      separated by single hyphens. Accepted values are preserved byte for byte. *)
  val of_string : string -> t option
  val to_string : t -> string
  val max_bytes : int
end
type 'guard numeric_endpoint = 'guard Framework_http_internal.Contract.numeric_endpoint
type 'guard slug_endpoint = 'guard Framework_http_internal.Contract.slug_endpoint
type route = Framework_http_internal.Contract.route
type t = Framework_http_internal.Contract.t

(** The listener's fresh correlation identifier, during live request handling
    when secure trace generation is configured. Client metadata is ignored. *)
val current_trace : unit -> Framework_core.Trace_id.t option

(** An explicitly configured request logger owned by the current live handler. *)
val request_logger : unit -> Framework_core.Scoped_log.t option

type response = Framework_http_internal.Reply.t
type ('input,'output) request_service = ('input,'output) Framework_http_internal.Scope.service
type request_service_error = Framework_http_internal.Scope.service_error = Closed

(** Calls are admitted only inside the originating live request handler and
    the provider's use period. Cancellation propagates. *)
val call_request : ('input,'output) request_service -> 'input -> ('output,request_service_error) result

type declaration_error = Invalid_declaration | Duplicate_declaration | Too_many_routes
type meth = Get | Head | Post
type access = Public of string | Protected of string
type csrf = Safe_method | Required
type integer_parameter = Framework_http_internal.Declaration.integer_parameter = private { minimum : int; maximum : int; default : int }
type numbered_query = Framework_http_internal.Declaration.numbered_query = private { page : integer_parameter; per_page : integer_parameter }
type rate_key = Framework_http_internal.Declaration.rate_key = Direct_ipv4 | Verified_account | Verified_tenant
type rate_limit = Framework_http_internal.Declaration.rate_limit = private { policy : string; limit : int; window_seconds : int; key : rate_key }
type manifest_entry = private {
  name : string; meth : meth; path : string; access : access; csrf : csrf; numbered_query : numbered_query option; cursor_query : bool; language_preferences : bool; json_api_query : Framework_core.Json_api.query_contract option; path_parameter : string option; slug_parameter : string option; rate_limit : rate_limit option;
}
val public_get : name:string -> path:Framework_core.Safe_url.t -> reason:string ->
  ((unit, unit) endpoint, declaration_error) result

(** Read bounded language preferences on an explicitly public GET. *)
val public_language_get : name:string -> path:Framework_core.Safe_url.t -> reason:string ->
  ((unit, Framework_core.Translation.preferences) endpoint, declaration_error) result

(** Match one terminal positive int64 segment in canonical decimal form.
    The prefix must be a canonical static path. Queries are rejected. *)
val public_numeric_get : name:string -> prefix:Framework_core.Safe_url.t -> parameter:string ->
  reason:string -> (unit numeric_endpoint, declaration_error) result
val numeric_link : 'guard numeric_endpoint -> Numeric_id.t -> Framework_core.Safe_url.t
val url_for_numeric_get : t -> name:string -> Numeric_id.t -> Framework_core.Safe_url.t option
val route_numeric : 'guard numeric_endpoint -> ('guard -> Numeric_id.t -> response) -> route

(** Match one terminal canonical slug. The prefix must be a canonical static
    path with space for the maximum slug. Queries are rejected. *)
val public_slug_get : name:string -> prefix:Framework_core.Safe_url.t -> parameter:string ->
  reason:string -> (unit slug_endpoint, declaration_error) result
val slug_link : 'guard slug_endpoint -> Slug.t -> Framework_core.Safe_url.t
val url_for_slug_get : t -> name:string -> Slug.t -> Framework_core.Safe_url.t option
val route_slug : 'guard slug_endpoint -> ('guard -> Slug.t -> response) -> route

type page_input = private { page : int; per_page : int }

(** Opt in to the public numbered-page query. Missing fields default to page 1
    and the declared size. Accept canonical positive decimal page (1..10,000)
    and per_page (1..100), once each, in either order. Invalid input returns
    HTTP 422 before handler invocation. *)
val public_paged_get : name:string -> path:Framework_core.Safe_url.t -> reason:string ->
  default_per_page:int -> ((unit, page_input) endpoint, declaration_error) result

(** Build a local URL from the numbered endpoint and its declared bounds. *)
val page_link : ('guard, page_input) endpoint -> page:int -> per_page:int ->
  (Framework_core.Safe_url.t, string) result

type cursor_input = Framework_core.Cursor_token.t option
val public_cursor_get : name:string -> path:Framework_core.Safe_url.t -> reason:string ->
  ((unit,cursor_input) endpoint, declaration_error) result

(** Opt in to bounded `fields[TYPE]` and direct `include` query admission.
    Invalid query parameters receive HTTP 400 before the handler runs. *)
val public_json_api_get : name:string -> path:Framework_core.Safe_url.t -> reason:string ->
  resource:'record Framework_core.Json_api.resource ->
  ((unit, 'record Framework_core.Json_api.query) endpoint, declaration_error) result

(** Opt into numbered JSON:API collections. The declared resource selection,
    [page[number]] and [page[size]] are admitted together before the handler
    runs. Invalid input receives the fixed JSON:API HTTP 400 response. *)
val public_paged_json_api_get : name:string -> path:Framework_core.Safe_url.t -> reason:string ->
  default_per_page:int -> max_per_page:int -> resource:'record Framework_core.Json_api.resource ->
  ((unit, 'record Framework_core.Json_api.Paged.t) endpoint, declaration_error) result

val cursor_link : (unit,cursor_input) endpoint -> Framework_core.Cursor_token.t -> Framework_core.Safe_url.t

(** Prefix names and canonical static paths before declaring or binding routes.
    Grouped routes use the ordinary registry and reverse-link API. *)
module Route_group : sig
  type t

  (** Compose a non-root static prefix and a dotted name prefix. Each name
      segment starts with a lowercase ASCII letter and continues with lowercase
      letters, digits, underscores or hyphens. A nested group is relative to
      its parent. Effective names and paths stay within 64 and 256 bytes. *)
  val make : ?parent:t -> name:string -> prefix:Framework_core.Safe_url.t -> unit ->
    (t, declaration_error) result

  (** Resolve a canonical child path and name. A child path of [/] identifies
      the prefix itself. Reviewed composition can also use this pair when
      declaring protected endpoints and their browser destinations. *)
  val target : t -> name:string -> path:Framework_core.Safe_url.t ->
    (string * Framework_core.Safe_url.t, declaration_error) result

  val public_get : t -> name:string -> path:Framework_core.Safe_url.t -> reason:string ->
    ((unit, unit) endpoint, declaration_error) result
  val public_language_get : t -> name:string -> path:Framework_core.Safe_url.t -> reason:string ->
    ((unit, Framework_core.Translation.preferences) endpoint, declaration_error) result
  val public_numeric_get : t -> name:string -> prefix:Framework_core.Safe_url.t -> parameter:string ->
    reason:string -> (unit numeric_endpoint, declaration_error) result
  val public_slug_get : t -> name:string -> prefix:Framework_core.Safe_url.t -> parameter:string ->
    reason:string -> (unit slug_endpoint, declaration_error) result
  val public_paged_get : t -> name:string -> path:Framework_core.Safe_url.t -> reason:string ->
    default_per_page:int -> ((unit, page_input) endpoint, declaration_error) result
  val public_cursor_get : t -> name:string -> path:Framework_core.Safe_url.t -> reason:string ->
    ((unit, cursor_input) endpoint, declaration_error) result
  val public_json_api_get : t -> name:string -> path:Framework_core.Safe_url.t -> reason:string ->
    resource:'record Framework_core.Json_api.resource ->
    ((unit, 'record Framework_core.Json_api.query) endpoint, declaration_error) result
  val public_paged_json_api_get : t -> name:string -> path:Framework_core.Safe_url.t -> reason:string ->
    default_per_page:int -> max_per_page:int -> resource:'record Framework_core.Json_api.resource ->
    ((unit, 'record Framework_core.Json_api.Paged.t) endpoint, declaration_error) result
end

val route : ('g,'i) endpoint -> ('g -> 'i -> response) -> route
val url_for_get : t -> name:string -> Framework_core.Safe_url.t option

(** Resolve a registered numbered GET within its declared bounds. JSON:API
    pagination uses a separate query grammar. *)
val url_for_paged_get : t -> name:string -> page:int -> per_page:int -> Framework_core.Safe_url.t option

(** Generate an initial page link for a registered JSON:API paged GET using its
    declared limits and default selection. Protected routes authorize each GET. *)
val url_for_paged_json_api_get : t -> name:string -> page:int -> per_page:int -> Framework_core.Safe_url.t option

(** Resolve a registered cursor GET using the canonical cursor token. *)
val url_for_cursor_get : t -> name:string -> Framework_core.Cursor_token.t -> Framework_core.Safe_url.t option
val create : route list -> (t, declaration_error) result
val routes : t -> manifest_entry list
val json_api : Framework_core.Json_api.document -> response
module Redirect : sig
  type status = Moved_permanently | Found | See_other | Temporary_redirect | Permanent_redirect

  (** Construct an empty, no-store redirect to a canonical local path.
      The default is 302 Found. Query strings and fragments are refused. *)
  val to_local : ?status:status -> Framework_core.Safe_url.t -> response option
end

val text : ?status:int -> string -> response

(** Plain text with the resolved Content-Language and Vary: Accept-Language. *)
val localized_text : Framework_core.Translation.rendered -> response

val html : ?status:int -> Framework_view.View.document -> response
