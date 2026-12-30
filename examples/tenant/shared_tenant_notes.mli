(** Reviewed shared-account notes repository and protected browser route. *)
val layout : Framework_db.Schema.Tenant_v1.t
val actions : Framework_db.Schema.action list
val grants : Framework_db.Schema.action list

type live
val bind : data:Framework_db.Postgres.pool -> issuer:Framework_db.Postgres.pool ->
  (live,Framework_db.Error.t) result

val routes : live:live option ->
  with_frame:(Framework_http_internal.Scope.t -> (unit -> Framework_http.Http.response) -> Framework_http.Http.response) ->
  current:(unit -> Account_service.t option) ->
  (Framework_http.Http.route list,Framework_http.Http.declaration_error) result

val routes_with_read_admission : Account_service.Shared_tenant.read_admission -> live:live option ->
  with_frame:(Framework_http_internal.Scope.t -> (unit -> Framework_http.Http.response) -> Framework_http.Http.response) ->
  current:(unit -> Account_service.t option) ->
  (Framework_http.Http.route list,Framework_http.Http.declaration_error) result
