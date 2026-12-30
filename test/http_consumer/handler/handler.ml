module H = Framework_http.Http
let bind (endpoint : (int, string) H.endpoint) =
  H.route endpoint (fun guard input -> H.text (Printf.sprintf "%d %s" guard input))
