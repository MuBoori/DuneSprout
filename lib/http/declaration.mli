type ('g,'i) t
type error = Invalid_declaration | Duplicate_declaration | Too_many_routes
type meth = Get | Head | Post
type access = Public of string | Protected of string
type integer_parameter = { minimum : int; maximum : int; default : int }
type numbered_query = { page : integer_parameter; per_page : integer_parameter }
type rate_key = Direct_ipv4 | Verified_account | Verified_tenant
type rate_limit = private { policy : string; limit : int; window_seconds : int; key : rate_key }
type entry = private { name:string; meth:meth; path:string; access:access; numbered_query:numbered_query option; cursor_query:bool; language_preferences:bool; json_api_query:Framework_core.Json_api.query_contract option; path_parameter:string option; slug_parameter:string option; rate_limit:rate_limit option }
val public_get : name:string -> path:Framework_core.Safe_url.t -> reason:string ->
  ((unit,'i) t, error) result
val rate_limit : name:string -> limit:int -> window_seconds:int -> (rate_limit, error) result
val tenant_rate_limit : name:string -> limit:int -> window_seconds:int -> (rate_limit, error) result
val account_rate_limit : name:string -> limit:int -> window_seconds:int -> (rate_limit, error) result
val protected_account_rate_limited_get : limit:rate_limit -> name:string -> path:Framework_core.Safe_url.t ->
  policy:string -> (('g,'i) t, error) result
val public_rate_limited_get : policy:rate_limit -> name:string -> path:Framework_core.Safe_url.t ->
  reason:string -> ((unit,unit) t, error) result
val public_language_get : name:string -> path:Framework_core.Safe_url.t -> reason:string ->
  ((unit, Framework_core.Translation.preferences) t, error) result
val asset : head:bool -> name:string -> path:Framework_core.Safe_url.t -> reason:string ->
  ((unit, bool) t, error) result
val public_cursor_get : name:string -> path:Framework_core.Safe_url.t -> reason:string ->
  ((unit,'i) t, error) result
val public_head : name:string -> path:Framework_core.Safe_url.t -> reason:string ->
  ((unit,'i) t, error) result
val public_json_api_get : name:string -> path:Framework_core.Safe_url.t -> reason:string ->
  query:Framework_core.Json_api.query_contract -> ((unit,'i) t, error) result
val public_paged_json_api_get : name:string -> path:Framework_core.Safe_url.t -> reason:string ->
  default_per_page:int -> max_per_page:int -> resource:'record Framework_core.Json_api.resource ->
  ((unit,'i) t * 'record Framework_core.Json_api.Paged.admission, error) result
val public_paged_get : name:string -> path:Framework_core.Safe_url.t -> reason:string ->
  default_per_page:int -> ((unit,'i) t * numbered_query, error) result
val protected_read : meth:meth -> name:string -> path:Framework_core.Safe_url.t ->
  policy:string -> (('g,'i) t, error) result
val browser_public_get : name:string -> path:Framework_core.Safe_url.t -> reason:string ->
  (('g,'i) t, error) result
val protected_post : name:string -> path:Framework_core.Safe_url.t -> policy:string ->
  (('g,'i) t, error) result
val protected_json_api_get : name:string -> path:Framework_core.Safe_url.t -> policy:string ->
  query:Framework_core.Json_api.query_contract -> (('g,'i) t, error) result
val protected_paged_json_api_get : name:string -> path:Framework_core.Safe_url.t -> policy:string ->
  default_per_page:int -> max_per_page:int -> resource:'record Framework_core.Json_api.resource ->
  (('g,'i) t * 'record Framework_core.Json_api.Paged.admission, error) result
val entry : ('g,'i) t -> entry
val url : ('g,'i) t -> Framework_core.Safe_url.t
val json_api_page_link : ('g,'i) t -> page:int -> per_page:int -> Framework_core.Safe_url.t option

module Numeric_id : sig
  type t
  val of_int64 : int64 -> t option
  val to_int64 : t -> int64
  val max_bytes : int
end
module Slug : sig
  type t
  val of_string : string -> t option
  val to_string : t -> string
  val max_bytes : int
end

type public_access
type protected_access
type _ segment = Numeric : Numeric_id.t segment | Slug : Slug.t segment
type ('access,'guard,'value) terminal
type ('access,'guard) numeric = ('access,'guard,Numeric_id.t) terminal
type ('access,'guard) slug = ('access,'guard,Slug.t) terminal
val public_numeric_get : name:string -> prefix:Framework_core.Safe_url.t -> parameter:string ->
  reason:string -> ((public_access,unit) numeric, error) result
val protected_numeric_get : name:string -> prefix:Framework_core.Safe_url.t -> parameter:string ->
  policy:string -> ((protected_access,'guard) numeric, error) result
val protected_tenant_rate_limited_numeric_get : limit:rate_limit -> name:string ->
  prefix:Framework_core.Safe_url.t -> parameter:string -> policy:string -> ((protected_access,'guard) numeric,error) result
val public_slug_get : name:string -> prefix:Framework_core.Safe_url.t -> parameter:string ->
  reason:string -> ((public_access,unit) slug, error) result
val protected_slug_get : name:string -> prefix:Framework_core.Safe_url.t -> parameter:string ->
  policy:string -> ((protected_access,'guard) slug, error) result
val terminal_entry : ('access,'guard,'value) terminal -> entry
val terminal_prefix : ('access,'guard,'value) terminal -> string
val terminal_segment : ('access,'guard,'value) terminal -> 'value segment
val terminal_url : ('access,'guard,'value) terminal -> 'value -> Framework_core.Safe_url.t
val terminal_parts : string -> (string * string) option
val terminal_parse : ('access,'guard,'value) terminal -> string -> 'value option
val terminal_value : ('access,'guard,'value) terminal -> string -> 'value option

type browser_role = Login_post | Edit_post | Action_post | Redirect_get
type browser_destination
val browser_destination : role:browser_role -> name:string -> path:Framework_core.Safe_url.t ->
  (browser_destination, error) result
val browser_role : browser_destination -> browser_role
val browser_name : browser_destination -> string
val browser_path : browser_destination -> string
