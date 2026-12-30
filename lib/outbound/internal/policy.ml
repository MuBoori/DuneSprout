type location = { host : string; port : int; path : string; query : string option }

let is_redirect = function 301 | 302 | 303 | 307 | 308 -> true | _ -> false

let cut text i = String.sub text 0 i, String.sub text (i + 1) (String.length text - i - 1)

let split path_query = match String.index_opt path_query '?' with
  | Some i -> let path, query = cut path_query i in path, Some query
  | None -> path_query, None

let location ~base value =
  let scheme = "https://" in
  if String.length value > 2048 || String.exists (fun c -> c <= ' ' || c = '\127' || c = '#') value then None
  else if String.starts_with ~prefix:scheme value then
    let skip = String.length scheme in
    let rest = String.sub value skip (String.length value - skip) in
    let authority, path_query = match String.index_opt rest '/' with
      | Some i -> String.sub rest 0 i, String.sub rest i (String.length rest - i)
      | None -> rest, "/" in
    (* [normalize_host] refuses user information, a query in the authority,
       IP literals and anything else that is not a DNS name. *)
    let host, port = match String.rindex_opt authority ':' with
      | None -> authority, Some 443
      | Some i ->
          let host, port = cut authority i in
          host, (match int_of_string_opt port with
                 | Some n when string_of_int n = port && n >= 1 && n <= 65535 -> Some n
                 | _ -> None) in
    match Endpoint.normalize_host host, port with
    | Ok host, Some port -> let path, query = split path_query in Some { host; port; path; query }
    | _ -> None
  else if String.starts_with ~prefix:"/" value && not (String.starts_with ~prefix:"//" value) then
    let path, query = split value in Some { host = Endpoint.host base; port = Endpoint.port base; path; query }
  else None

let may_redirect ~from ~target = match Endpoint.endpoint_class from, Endpoint.endpoint_class target with
  | Endpoint.External, Endpoint.Internal _ -> false
  | Endpoint.External, Endpoint.External | Endpoint.Internal _, _ -> true

let may_send_body ~from ~target = match Endpoint.endpoint_class from, Endpoint.endpoint_class target with
  | Endpoint.Internal _, Endpoint.External -> false
  | Endpoint.External, _ | Endpoint.Internal _, Endpoint.Internal _ -> true

let remaining_ms ~total_ms ~elapsed = max 1 (total_ms - int_of_float (Mtime.Span.to_float_ns elapsed /. 1e6))

type retry = Retry_after_ms of int | Stop

let retryable_before_write = function
  | Error.Connect_failed | Error.Timeout (Error.Connect | Error.Handshake)
  | Error.Tls_refused Status_record.Helper_failed -> true
  | _ -> false

(* The engine reports a relay that ended before a whole response, without a
   deadline or a broken helper, as [Malformed_response]. *)
let retryable_after_write error ~ended_unanswered = error = Error.Malformed_response && ended_unanswered

(* [base] doubled [attempt - 1] times, at most [limit]: it stops doubling
   before a product could pass [limit], so nothing overflows. *)
let rec ceiling base limit attempt =
  if base >= limit then limit
  else if attempt <= 1 then base
  else if base > limit / 2 then limit
  else ceiling (2 * base) limit (attempt - 1)

let retry policy ~eligible ~attempt ~random outcome =
  match policy with
  | Endpoint.No_retries -> Stop
  | Endpoint.Retry { attempts; base_backoff_ms; max_backoff_ms; retry_statuses } ->
      let allowed = match outcome with
        | `Status status -> List.mem status retry_statuses
        | `Before_write error -> retryable_before_write error
        | `After_write (error, ended_unanswered) -> retryable_after_write error ~ended_unanswered in
      if not eligible || not allowed || attempt >= attempts then Stop
      else
        let most = ceiling base_backoff_ms max_backoff_ms attempt in
        Retry_after_ms (most / 2 + random (most - most / 2 + 1))

type jitter = { state : Random.State.t; lock : Mutex.t }
let jitter () = { state = Random.State.make_self_init (); lock = Mutex.create () }
let draw { state; lock } bound = Mutex.protect lock (fun () -> Random.State.int state bound)
