(** Reviewed injection of an offloaded provider into one HTTP or queue callback. *)
val route : ('guard,'input) Framework_http.Http.endpoint ->
  scope:('guard -> Framework_storage_bootstrap.offloaded option) ->
  (Framework_storage.t -> 'guard -> 'input -> Framework_http.Http.response) ->
  Framework_http.Http.route

val bind_job : 'input Queue_declaration.job ->
  scope:('input -> Framework_storage_bootstrap.offloaded option) ->
  (Framework_storage.t -> 'input Queue_bootstrap.context -> 'input -> Queue_bootstrap.handler_result) ->
  Queue_bootstrap.binding

val create_upload : Framework_storage.t -> Framework_storage.Key.t ->
  Framework_core.Multipart.upload -> (unit,Framework_storage.error) result
(** Publish one admitted upload through an authorized scoped caller. The key
    is selected separately; the submitted filename never selects it. *)
