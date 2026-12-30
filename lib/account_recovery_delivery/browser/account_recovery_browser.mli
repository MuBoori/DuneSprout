(** Opt-in recovery extension for the normal linked account browser. *)
val routes : service:Account_recovery_delivery.t -> admission:Admission.recovery ->
  clock:_ Eio.Time.Mono.t ->
  with_frame:(Framework_http_internal.Scope.t -> (unit -> Framework_http.Http.response) -> Framework_http.Http.response) ->
  current:(unit -> Account_service.t option) ->
  select:(unit -> Framework_http.Http.response -> Framework_http.Http.response) ->
  (Framework_http.Http.route list, Framework_http.Http.declaration_error) result

val producer_routes : service:Account_recovery_delivery.producer -> admission:Admission.recovery ->
  clock:_ Eio.Time.Mono.t ->
  with_frame:(Framework_http_internal.Scope.t -> (unit -> Framework_http.Http.response) -> Framework_http.Http.response) ->
  current:(unit -> Account_service.t option) ->
  select:(unit -> Framework_http.Http.response -> Framework_http.Http.response) ->
  (Framework_http.Http.route list, Framework_http.Http.declaration_error) result

val routes_offline :
  with_frame:(Framework_http_internal.Scope.t -> (unit -> Framework_http.Http.response) -> Framework_http.Http.response) ->
  current:(unit -> Account_service.t option) ->
  select:(unit -> Framework_http.Http.response -> Framework_http.Http.response) ->
  (Framework_http.Http.route list, Framework_http.Http.declaration_error) result
