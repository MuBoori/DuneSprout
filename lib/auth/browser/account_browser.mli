type live
val make_live : Account_service.server ->
  (Framework_http_internal.Scope.t -> Account_service.delivery) -> live
val routes : live:live option ->
  select:(unit -> Framework_http.Http.response -> Framework_http.Http.response) ->
  (Framework_http.Http.route list, Framework_http.Http.declaration_error) result

val form_plan : Framework_http_internal.Reply.reservation -> Account_service.approved_form -> Framework_http_internal.Reply.plan
val routes_with : live:live option ->
  select:(unit -> Framework_http.Http.response -> Framework_http.Http.response) ->
  extend:(with_frame:(Framework_http_internal.Scope.t -> (unit -> Framework_http_internal.Reply.t) ->
    Framework_http_internal.Reply.t) -> current:(unit -> Account_service.t option) ->
    (Framework_http.Http.route list,Framework_http.Http.declaration_error) result) ->
  (Framework_http.Http.route list, Framework_http.Http.declaration_error) result

type login_flash = Account_service.Flash.notice = Signed_in

(** Opt-in account routes for a provisioned flash table. The classified
    notice follows confirmed login rotation and is released on at most one
    confirmed eligible account page. Extension routes and ordinary recipient
    reads do not consume it. *)
val routes_with_login_flash : notice:login_flash -> live:live option ->
  select:(unit -> Framework_http.Http.response -> Framework_http.Http.response) ->
  extend:(with_frame:(Framework_http_internal.Scope.t -> (unit -> Framework_http_internal.Reply.t) ->
    Framework_http_internal.Reply.t) -> current:(unit -> Account_service.t option) ->
    (Framework_http.Http.route list,Framework_http.Http.declaration_error) result) ->
  (Framework_http.Http.route list, Framework_http.Http.declaration_error) result

val routes_with_recent : live:live option ->
  select:(unit -> Framework_http.Http.response -> Framework_http.Http.response) ->
  extend:(with_frame:(Framework_http_internal.Scope.t -> (unit -> Framework_http_internal.Reply.t) ->
    Framework_http_internal.Reply.t) -> current:(unit -> Account_service.t option) ->
    (Framework_http.Http.route list,Framework_http.Http.declaration_error) result) ->
  (Framework_http.Http.route list, Framework_http.Http.declaration_error) result

val recent_purposes : Account_service.recent_declaration list
