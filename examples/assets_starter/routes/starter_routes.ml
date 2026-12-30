module H = Framework_http.Http
module V = Framework_view.View

let ( let* ) = Result.bind

let public name path title ?assets () =
  let* path = Framework_core.Safe_url.of_string path
    |> Result.map_error (fun _ -> H.Invalid_declaration) in
  let* endpoint = H.public_get ~name ~path ~reason:"Public starter page" in
  Ok (H.route endpoint (fun () () -> H.html (V.page ~title ?assets V.[h1 [text title]])))

let make ~entry ~static_routes =
  let* home = public "starter.home" "/" "Frontend starter" ~assets:entry () in
  let* plain = public "starter.plain" "/plain" "Plain page" () in
  H.create (home :: plain :: static_routes)
