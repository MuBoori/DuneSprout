type t
type prepared
type connection = Close | Reuse
type wire = private { head : string; body : string; connection : connection }
type emergency = Bad_request | Incomplete | Too_large | Expectation_failed
               | Too_many_headers | Unsupported_version | Timeout | Internal_error
val frontend_page : Framework_view.View.document -> t
val json_api : Framework_core.Json_api.document -> t
val invalid_json_api_query : t
val signed_response : t -> t
val vary_accept : t -> t
val not_acceptable : t
module Redirect : sig
  type status = Moved_permanently | Found | See_other | Temporary_redirect | Permanent_redirect

  (** Construct an empty, no-store redirect to a canonical local path.
      The default is 302 Found. Query strings and fragments are refused. *)
  val to_local : ?status:status -> Framework_core.Safe_url.t -> t option
end

val text : ?status:int -> string -> t
val internal_failure : media:Http_error.representation -> trace:Framework_core.Trace_id.t option -> t
val localized_text : Framework_core.Translation.rendered -> t
val html : ?status:int -> Framework_view.View.document -> t
type asset_snapshot
val asset_snapshot : tag:string -> Framework_view.Asset_manifest.asset -> string -> asset_snapshot
val asset : not_modified:bool -> asset_snapshot -> t
val method_not_allowed : Declaration.meth list -> t
val scope_response : Scope.t -> t -> t
val prepare : ?connection:connection -> Scope.t -> head_only:bool -> t -> prepared
val wire : prepared -> wire
val authorize : Scope.t -> prepared -> unit
val emergency : head_only:bool -> emergency -> wire

module Browser_output : sig
  type profile = Browser_origin.profile = Loopback | Protected
  type layout
  type projection
  type login_action
  type edit_action
  type action_destination
  type clean_target
  type read_document
  type form_document
  type session_value
  type csrf_value
  type pair
  type t
  type form_result = Ready | Validation_failed | Revision_conflict
  val layout : title:string -> introduction:string -> layout option
  val projection : string -> projection option
  val login_action : Declaration.browser_destination -> login_action option
  val edit_action : Declaration.browser_destination -> edit_action option
  val action_destination : Declaration.browser_destination -> action_destination option
  type action
  val action : label:string -> destination:action_destination -> fields:(string * string) list -> action option

  (** Resolve one named Action_post among the linked route's declared uses. *)
  val named_action : destinations:Declaration.browser_destination list -> name:string ->
    Framework_view.View.Form.t -> action option

  (** Up to 64 actions and 16 paragraphs, still subject to the wire limit. *)
  val max_actions : int
  val actions_form : layout -> paragraphs:string list -> action list -> form_document option
  val has_validation_errors : form_document -> bool
  val action_form : layout -> action_destination -> form_document
  val clean_target : Declaration.browser_destination -> clean_target option
  val private_detail : layout -> projection -> read_document

  (** One to three authored field labels and messages, each a UTF-8 line of
      at most 160 bytes. Renders a private 422 page with one declared return
      link and no form or tokens. *)
  val private_form_feedback : layout -> issues:(string * string) list ->
    return_to:clean_target -> return_label:string -> read_document option
  val login_form : layout -> login_action -> form_document
  val recovery_request_form : layout -> action_destination -> form_document
  val recovery_redeem_form : layout -> action_destination -> form_document
  val recent_password_form : layout -> action_destination -> form_document
  val edit_form : layout -> edit_action -> projection -> form_document
  val session_value : string -> session_value option
  val csrf_value : string -> csrf_value option
  val pair : session_value -> csrf_value -> pair
  val private_read : read_document -> t
  val private_json_api : Framework_core.Json_api.document -> t
  val private_json_api_invalid_query : t
  val validation_errors : Framework_core.Validation_messages.document -> t
  val clean_form : form_result -> form_document -> csrf_value -> t
  val new_session_form : form_document -> pair -> t
  val clean_redirect : clean_target -> t
  val issued_redirect : clean_target -> pair -> t
  val cleared_redirect : clean_target -> t
end

type retry_after
val retry_after : int -> retry_after option
val rate_limited : retry_after -> t
type terminal_denial = Denied | Missing | Conflict | Invalid_input | Body_too_large | Not_acceptable
                     | Rate_limited of retry_after | Unavailable
type browser_failure = Delivery_unavailable
type reservation
type plan
type browser_renderer = unit -> (Browser_output.t, browser_failure) result

(** Render-only scope. Cannot admit a browser route or borrow browser input. *)
val with_browser_request : ?trace:Framework_core.Trace_id.t ->
  ?log_sink:Framework_core.Scoped_log.Adapter.sink -> profile:Browser_output.profile -> clock:_ Eio.Time.Mono.t ->
  expires:Mtime.t -> (Scope.t -> 'a) -> 'a
val with_listener_request : ?trace:Framework_core.Trace_id.t ->
  ?log_sink:Framework_core.Scoped_log.Adapter.sink -> origin:Browser_origin.t -> clock:_ Eio.Time.Mono.t ->
  expires:Mtime.t -> (Scope.t -> 'a) -> 'a
val admits_listener : Scope.t -> Browser_origin.t -> bool
val with_browser_entry : ?json_api:bool -> Scope.t -> (unit -> t) -> t
val check_browser_entry : Scope.t -> unit
val check_browser_reservation : Scope.t -> reservation -> unit
val unchanged_cookies : reservation -> browser_renderer -> plan
val after_confirmed_issue : reservation -> browser_renderer -> plan
val after_confirmed_clear : reservation -> browser_renderer -> plan
val stage_browser : Scope.t -> (reservation -> (plan, terminal_denial) result) ->
  (t, terminal_denial) result
