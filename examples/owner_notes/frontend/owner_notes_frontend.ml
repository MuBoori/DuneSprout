(* Reviewed assembly for the optional client and its authenticated data route. *)
open Framework_http_internal
module H = Framework_http.Http
module V = Framework_view.View
module Assets = Framework_view.Asset_manifest
module D = Declaration
module A = Account_service
module B = Reply.Browser_output
module J = Framework_core.Json_api
module N = Owner_notes
let ( let* ) = Result.bind
let checked value = Result.map_error (fun _ -> H.Invalid_declaration) value

let program = "static/notes.js"

let shell () =
  let* manifest = checked (Assets.static [program]) in
  let* assets = checked (Assets.entrypoint manifest ~name:program) in
  let url path = checked (Framework_core.Safe_url.of_string path) in
  let* path = url "/notes-app" in
  let* sign_in = url "/login" in
  let* fallback = url "/account/notes" in
  let* endpoint = H.public_get ~name:"notes.frontend" ~path ~reason:"Same-origin notes client" in
  let handler () () =
    let page = V.layout ~title:"Notes workspace" ~assets V.[
      h1 [text "Notes workspace"];
      p [a sign_in ~label:"Sign in"; text " · "; a fallback ~label:"Use server-rendered notes"];
    ] in
    Framework_http_bootstrap.Assets.frontend_page page in
  Ok (H.route endpoint handler)

let data_route ~pool ~select ~with_frame ~current =
  let* path = checked (Framework_core.Safe_url.of_string "/account/notes/data") in
  let name = "accounts.notes.data" in
  let* endpoint = checked (D.protected_read ~meth:Get ~name ~path ~policy:"accounts.authenticated") in
  let* destination = checked (D.browser_destination ~role:Redirect_get ~name ~path) in
  let* resource = checked (J.resource ~type_:"owner-note" ~id:(fun (note:N.note) -> Int64.to_string note.id) [
    J.attribute "body" (fun (note:N.note) -> String note.body);
    J.attribute "revision" (fun (note:N.note) -> String (Int64.to_string note.revision));
  ]) in
  let prepare scope request =
    Reply.stage_browser scope (fun attempt ->
      match pool,current () with
      | Some pool,Some service ->
          let* input = A.Input.recipient_read scope attempt request in
          A.Recipient.with_reader ~pool service scope attempt input (fun grant ->
            let* notes = N.list ~pool grant |> Result.map_error (fun _ -> Reply.Unavailable) in
            let* document = J.collection ~max_bytes:65536 resource notes
              |> Result.map_error (fun _ -> Reply.Unavailable) in
            Ok (Reply.unchanged_cookies attempt (fun () -> Ok (B.private_json_api document))))
      | _ -> Error Reply.Unavailable)
    |> Result.map (fun response -> (),response)
    |> Result.map_error (fun _ -> Contract.Forbidden) in
  Ok (H.route (Contract.bind_linked_browser endpoint ~serves:(D.browser_role destination)
    ~uses:[] ~with_frame ~prepare) select)
