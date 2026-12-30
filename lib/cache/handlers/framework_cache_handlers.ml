module Http = Framework_http.Http

let route ~clock endpoint ~scope handler =
  Http.route endpoint (fun guard input ->
    match scope guard with
    | None -> Http.text ~status:503 "Service unavailable"
    | Some cache ->
        Framework_cache.Caller.with_caller ~clock cache (fun caller -> handler caller guard input))

let bind_job ~clock job ~scope handler =
  Queue_bootstrap.bind job (fun context payload ->
    match scope payload with
    | None -> Queue_bootstrap.Reject
    | Some cache ->
        Framework_cache.Caller.with_caller ~clock cache (fun caller -> handler caller context payload))
