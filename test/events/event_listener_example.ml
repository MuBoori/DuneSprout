module Http = Framework_http.Http
module Log = Framework_core.Scoped_log

let isolated service logger storage cache =
  let storage_key = Result.get_ok (Framework_storage.Key.of_string "missing") in
  let cache_key = Result.get_ok (Framework_cache_scoped.Key.bool "missing") in
  Http.current_trace () = None && Http.request_logger () = None &&
  Http.call_request service () = Error Http.Closed &&
  Log.emit logger Info Checkpoint = Closed &&
  Framework_storage.read storage storage_key = Error Closed &&
  Framework_cache_scoped.get cache cache_key = Error Unavailable

let send publisher value = Framework_events.publish publisher value
