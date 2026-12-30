open Framework_http
open Framework_http_internal

let ( let* ) = Result.bind
let checked result = Result.map_error (fun _ -> ()) result

let assemble ordinary =
  let* routes = checked ordinary in
  let* path = checked (Framework_core.Safe_url.of_string "/private") in
  let* declaration = checked (Declaration.protected_read ~meth:Get ~name:"private" ~path
    ~policy:"authentication-not-configured") in
  let endpoint = Contract.bind declaration ~prepare:(fun _ _ -> Error Contract.Forbidden) in
  let private_route = Http.route endpoint (fun () () -> Http.text ~status:403 "Forbidden") in
  checked (Http.create (private_route :: routes))

let valid_locale raw = Option.is_some (Framework_core.Translation.locale raw)

let recent_purposes = Account_browser.recent_purposes

let create ?(recent=false) ?(paged_notices=false) ?live ?notices ?locale () =
  assemble (
    let* ordinary = Demo_controllers.App.routes ?locale () in
    let select = Demo_controllers.App.select_account_reply in
    let bind = if recent then Account_browser.routes_with_recent else Account_browser.routes_with in
    let notices_routes = if paged_notices then Notice_browser.routes_with_pagination else Notice_browser.routes in
    let* accounts = bind ~live ~select ~extend:(notices_routes ~live:notices ~select) in
    Ok (ordinary @ accounts))
