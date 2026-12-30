module Http = Framework_http.Http

let check () =
  let ( let* ) = Result.bind in
  let name = "example.health" and path = "/example/health" in
  let reason = "Explicit public liveness probe" in
  let failed value = Result.map_error (fun _ -> ()) value in
  let* url = failed (Framework_core.Safe_url.of_string path) in
  let* endpoint = failed (Http.public_get ~name ~path:url ~reason) in
  let route = Http.route endpoint (fun () () -> Http.text "healthy") in
  let* registry = failed (Http.create [route]) in
  match Http.routes registry with
  | [{name=actual_name;path=actual_path;meth=Get;access=Public actual_reason;csrf=Safe_method;_}]
    when actual_name = name && actual_path = path && actual_reason = reason -> Ok ()
  | _ -> Error ()
