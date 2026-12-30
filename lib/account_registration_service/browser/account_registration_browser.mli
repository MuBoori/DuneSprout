(** Opt-in registration extension for the normal linked account browser. *)
val routes : service:Account_registration_service.t -> admission:Admission.registration ->
  clock:_ Eio.Time.Mono.t ->
  with_frame:(Framework_http_internal.Scope.t -> (unit -> Framework_http.Http.response) -> Framework_http.Http.response) ->
  current:(unit -> Account_service.t option) ->
  select:(unit -> Framework_http.Http.response -> Framework_http.Http.response) ->
  (Framework_http.Http.route list, Framework_http.Http.declaration_error) result

(** The online registry's declarations without any live registration authority. *)
val routes_offline :
  with_frame:(Framework_http_internal.Scope.t -> (unit -> Framework_http.Http.response) -> Framework_http.Http.response) ->
  current:(unit -> Account_service.t option) ->
  select:(unit -> Framework_http.Http.response -> Framework_http.Http.response) ->
  (Framework_http.Http.route list, Framework_http.Http.declaration_error) result
