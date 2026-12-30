type t
type start_error = Invalid_configuration | Services_unavailable
val with_local : stdenv:Caqti_eio.stdenv -> domain_mgr:_ Eio.Domain_manager.t -> uri:string ->
  Queue_bootstrap.registry -> (t -> ('a, start_error) result) ->
  ('a,start_error) result
val routes : live:t option ->
  select:(unit -> Framework_http.Http.response -> Framework_http.Http.response) ->
  with_frame:(Framework_http_internal.Scope.t -> (unit -> Framework_http_internal.Reply.t) -> Framework_http_internal.Reply.t) ->
  current:(unit -> Account_service.t option) -> (Framework_http.Http.route list,Framework_http.Http.declaration_error) result

val routes_with_pagination : live:t option ->
  select:(unit -> Framework_http.Http.response -> Framework_http.Http.response) ->
  with_frame:(Framework_http_internal.Scope.t -> (unit -> Framework_http_internal.Reply.t) -> Framework_http_internal.Reply.t) ->
  current:(unit -> Account_service.t option) -> (Framework_http.Http.route list,Framework_http.Http.declaration_error) result
