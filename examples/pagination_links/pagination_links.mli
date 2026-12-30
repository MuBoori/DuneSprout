(** Outbound navigation for a numbered paginator. Supply the canonical local
    GET path, for example one obtained from [Framework_http.Http.url_for_get].
    [last] is present only for counted results with a reachable last page. *)
type t = private {
  first : Framework_core.Safe_url.t;
  current : Framework_core.Safe_url.t;
  previous : Framework_core.Safe_url.t option;
  next : Framework_core.Safe_url.t option;
  last : Framework_core.Safe_url.t option;
}

val simple : base:Framework_core.Safe_url.t -> 'r Framework_db.Query.Pagination.simple ->
  (t, string) result
val counted : base:Framework_core.Safe_url.t -> 'r Framework_db.Query.Pagination.counted ->
  (t, string) result

(** Use the path and parameter bounds of the declared numbered endpoint. *)
val simple_for : ('guard, Framework_http.Http.page_input) Framework_http.Http.endpoint ->
  'r Framework_db.Query.Pagination.simple -> (t, string) result
val counted_for : ('guard, Framework_http.Http.page_input) Framework_http.Http.endpoint ->
  'r Framework_db.Query.Pagination.counted -> (t, string) result

(** Preserve the admitted JSON:API selection in local navigation links.
    The result's page number and size must match the admitted request. *)
val simple_json_api : 'record Framework_core.Json_api.Paged.t ->
  'row Framework_db.Query.Pagination.simple -> (Framework_core.Json_api.links, string) result
val counted_json_api : 'record Framework_core.Json_api.Paged.t ->
  'row Framework_db.Query.Pagination.counted -> (Framework_core.Json_api.links, string) result
