type ('g,'i) endpoint
type 'g numeric_endpoint
type 'g slug_endpoint
val endpoint_url : ('g,'i) endpoint -> Framework_core.Safe_url.t
val numbered_query : ('g,'i) endpoint -> Declaration.numbered_query option
type route
type t
type denial = Forbidden | Invalid_input | Invalid_json_api_query
  | Rate_limited of Reply.retry_after | Unavailable
val bind : ('g,'i) Declaration.t ->
  prepare:(Scope.t -> Ingress.t -> ('g * 'i, denial) result) -> ('g,'i) endpoint

val bind_signed : ('g,'i) Declaration.t ->
  prepare:(Scope.t -> Ingress.t -> ('g * 'i, denial) result) -> ('g,'i) endpoint
val bind_signed_terminal : (Declaration.protected_access,'g,'i) Declaration.terminal ->
  prepare:(Scope.t -> Ingress.t -> 'i -> ('g, denial) result) -> ('g,'i) endpoint

(** Match only the exact target of a static GET. The frame may admit its
    continuation once within the current live browser entry. *)
val bind_browser : ('g,'i) Declaration.t ->
  with_frame:(Scope.t -> (unit -> Reply.t) -> Reply.t) ->
  prepare:(Scope.t -> Ingress.t -> ('g * 'i, denial) result) -> ('g,'i) endpoint
val bind_linked_browser : ('g,'i) Declaration.t -> serves:Declaration.browser_role ->
  uses:Declaration.browser_destination list ->
  with_frame:(Scope.t -> (unit -> Reply.t) -> Reply.t) ->
  prepare:(Scope.t -> Ingress.browser_input -> ('g * 'i, denial) result) ->
  ('g,'i) endpoint

(** Register a multipart policy on an exact protected action POST. The
    preparation must consume the body with the same policy. *)
val bind_linked_multipart : ('g,'i) Declaration.t -> policy:Framework_core.Multipart.policy ->
  uses:Declaration.browser_destination list ->
  with_frame:(Scope.t -> (unit -> Reply.t) -> Reply.t) ->
  prepare:(Scope.t -> Ingress.browser_input -> ('g * 'i, denial) result) ->
  ('g,'i) endpoint
val bind_public_numeric : (Declaration.public_access,unit) Declaration.numeric -> unit numeric_endpoint
val bind_protected_numeric_browser : (Declaration.protected_access,'g) Declaration.numeric ->
  with_frame:(Scope.t -> (unit -> Reply.t) -> Reply.t) ->
  prepare:(Scope.t -> Ingress.browser_input -> Declaration.Numeric_id.t -> ('g, denial) result) ->
  'g numeric_endpoint
val route_numeric_with_scope : 'g numeric_endpoint -> (Scope.t -> 'g -> Declaration.Numeric_id.t -> Reply.t) -> route
val route_numeric : 'g numeric_endpoint -> ('g -> Declaration.Numeric_id.t -> Reply.t) -> route
val numeric_link : 'g numeric_endpoint -> Declaration.Numeric_id.t -> Framework_core.Safe_url.t
val url_for_numeric_get : t -> name:string -> Declaration.Numeric_id.t -> Framework_core.Safe_url.t option
val bind_public_slug : (Declaration.public_access,unit) Declaration.slug -> unit slug_endpoint
val bind_protected_slug_browser : (Declaration.protected_access,'g) Declaration.slug ->
  with_frame:(Scope.t -> (unit -> Reply.t) -> Reply.t) ->
  prepare:(Scope.t -> Ingress.browser_input -> Declaration.Slug.t -> ('g, denial) result) ->
  'g slug_endpoint
val route_slug_with_scope : 'g slug_endpoint -> (Scope.t -> 'g -> Declaration.Slug.t -> Reply.t) -> route
val route_slug : 'g slug_endpoint -> ('g -> Declaration.Slug.t -> Reply.t) -> route
val slug_link : 'g slug_endpoint -> Declaration.Slug.t -> Framework_core.Safe_url.t
val url_for_slug_get : t -> name:string -> Declaration.Slug.t -> Framework_core.Safe_url.t option
val route_with_scope : ('g,'i) endpoint -> (Scope.t -> 'g -> 'i -> Reply.t) -> route
val route : ('g,'i) endpoint -> ('g -> 'i -> Reply.t) -> route
val url_for_get : t -> name:string -> Framework_core.Safe_url.t option
val numbered_base : t -> name:string -> (Framework_core.Safe_url.t * Declaration.numbered_query) option
val url_for_paged_json_api_get : t -> name:string -> page:int -> per_page:int -> Framework_core.Safe_url.t option
val cursor_base : t -> name:string -> Framework_core.Safe_url.t option
val create : route list -> (t, Declaration.error) result
val owned_here : t -> bool
val entries : t -> Declaration.entry list

val ordinary_public_reads : t -> bool
(** Check the actual route bindings as well as declaration metadata. *)

val multipart_policy : t -> meth:string -> target:string -> Framework_core.Multipart.policy option
(** Look up the policy of an exact multipart POST before reading its body. *)

val handle : t -> Scope.t -> Ingress.t -> Reply.t
