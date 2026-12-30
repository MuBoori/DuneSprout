(** Reviewed composition for handlers that declare a scoped cache. *)

(** Resolve a preauthorized cache using the prepared endpoint guard. A closed
    mapping yields HTTP 503. The handler receives a new caller for this invocation
    and its originating fiber. *)
val route : clock:_ Eio.Time.Mono.t -> ('guard,'input) Framework_http.Http.endpoint ->
  scope:('guard -> Framework_cache.scoped option) ->
  (Framework_cache_scoped.t -> 'guard -> 'input -> Framework_http.Http.response) ->
  Framework_http.Http.route

(** Resolve a preauthorized cache for the decoded job. A closed mapping rejects
    the job. Each attempt receives a new caller that closes when the handler
    returns, raises or is cancelled. *)
val bind_job : clock:_ Eio.Time.Mono.t -> 'input Queue_declaration.job ->
  scope:('input -> Framework_cache.scoped option) ->
  (Framework_cache_scoped.t -> 'input Queue_bootstrap.context -> 'input -> Queue_bootstrap.handler_result) ->
  Queue_bootstrap.binding
