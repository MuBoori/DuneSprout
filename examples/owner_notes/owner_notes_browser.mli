(** Reviewed application wiring for bounded owner-private notes. Link with
    [Account_browser.routes_with] and the dedicated PostgreSQL pool. [None] supports offline declaration discovery. *)
val routes : pool:Framework_db.Postgres.pool option ->
  select:(unit -> Framework_http.Http.response -> Framework_http.Http.response) ->
  with_frame:(Framework_http_internal.Scope.t -> (unit -> Framework_http.Http.response) -> Framework_http.Http.response) ->
  current:(unit -> Account_service.t option) ->
  (Framework_http.Http.route list, Framework_http.Http.declaration_error) result

(** Opt in to verified-account admission for the notes GET. Mutations retain
    their ordinary CSRF and authorization checks. *)
val routes_with_read_admission : Account_service.Recipient.read_admission ->
  pool:Framework_db.Postgres.pool option ->
  select:(unit -> Framework_http.Http.response -> Framework_http.Http.response) ->
  with_frame:(Framework_http_internal.Scope.t -> (unit -> Framework_http.Http.response) -> Framework_http.Http.response) ->
  current:(unit -> Account_service.t option) ->
  (Framework_http.Http.route list, Framework_http.Http.declaration_error) result
