open Framework_http_internal
module Http = Framework_http.Http
module S = Account_service
module B = Reply.Browser_output
module D = Declaration
let ( let* ) = Result.bind

type live = { server : S.server; delivery : Scope.t -> S.delivery }
let make_live server delivery = {server; delivery}

let recent_purposes = S.Recent.[declaration email; declaration expiry]

let recent_routes ~select ~with_frame ~current =
  let checked result = Result.map_error (fun _ -> Http.Invalid_declaration) result in
  let required value = Option.to_result ~none:Http.Invalid_declaration value in
  let section ~name ~confirm_path ~read_path ~purpose ~read ~title ~description =
    let catalog role suffix path declare =
      let* path = checked (Framework_core.Safe_url.of_string path) in
      let name = "accounts.recent." ^ name ^ "." ^ suffix in
      let* destination = checked (D.browser_destination ~role ~name ~path) in
      let* declaration = checked (declare ~name ~path) in
      Ok (destination,declaration) in
    let* form,form_get = catalog Redirect_get "form" confirm_path
      (D.protected_read ~meth:Get ~policy:"accounts.authenticated") in
    let* submit,confirm_post = catalog Action_post "confirm" confirm_path
      (D.protected_post ~policy:"accounts.authenticated") in
    let* read_destination,protected_get = catalog Redirect_get "view" read_path
      (D.protected_read ~meth:Get ~policy:"accounts.recent_password") in
    let* submit_action = required (B.action_destination submit) in
    let* target = required (B.clean_target read_destination) in
    let* layout = required (B.layout ~title ~introduction:description) in
    let* confirm_layout = required (B.layout ~title:"Confirm password"
      ~introduction:("Confirm your current password to view " ^ title ^ ".")) in
    let bind declaration destination uses prepare =
      let stage scope input =
        Reply.stage_browser scope (fun attempt ->
          match current () with
          | None -> Error Reply.Unavailable
          | Some service -> prepare service scope attempt input)
        |> Result.map (fun response -> (),response)
        |> Result.map_error (fun _ -> Contract.Forbidden) in
      Http.route (Contract.bind_linked_browser declaration ~serves:(D.browser_role destination)
        ~uses ~with_frame ~prepare:stage) select in
    let show_form service scope attempt input =
      let* data = S.Input.recipient_read scope attempt input in
      let* approved = S.Recent.form purpose service scope attempt data (B.recent_password_form confirm_layout submit_action) in
      Ok (Account_bridge.form_plan attempt approved) in
    let confirm service scope attempt input =
      let* data = S.Input.recovery_post ~expected:["password"] scope attempt input in
      let* confirmed = S.Recent.confirm purpose service scope attempt data in
      let scope = S.Recent.confirmed_scope attempt confirmed in
      Ok (Reply.unchanged_cookies attempt (fun () -> Scope.check_writing scope; Ok (B.clean_redirect target))) in
    let protected service scope attempt input =
      let* data = S.Input.recipient_read scope attempt input in
      let* value = read service scope attempt data in
      let* projection = Option.to_result ~none:Reply.Unavailable (B.projection value) in
      Ok (Reply.unchanged_cookies attempt (fun () -> Ok (B.private_read (B.private_detail layout projection)))) in
    Ok [bind form_get form [submit] show_form;
        bind confirm_post submit [read_destination] confirm;
        bind protected_get read_destination [] protected] in
  let* email = section ~name:"email" ~confirm_path:"/account/confirm-password"
    ~read_path:"/account/sign-in-email" ~purpose:S.Recent.email ~read:S.Recent.read_email
    ~title:"Sign-in email" ~description:"The email address for this account." in
  let* expiry = section ~name:"session" ~confirm_path:"/account/confirm-session"
    ~read_path:"/account/session-expiry" ~purpose:S.Recent.expiry ~read:S.Recent.read_expiry
    ~title:"Session expiry" ~description:"Current idle deadline in UTC epoch milliseconds." in
  Ok (email @ expiry)

let compose ~recent ~login_flash ~live ~select ~extend =
  let checked result = Result.map_error (fun _ -> Http.Invalid_declaration) result in
  let required value = Option.to_result ~none:Http.Invalid_declaration value in
  let catalog role name path declare =
    let* path = checked (Framework_core.Safe_url.of_string path) in
    let* destination = checked (D.browser_destination ~role ~name ~path) in
    let* declaration = checked (declare ~name ~path) in
    Ok (destination, declaration) in
  let* login, login_get = catalog Redirect_get "accounts.login.form" "/login"
      (D.browser_public_get ~reason:"Account sign-in form") in
  let* submit, login_post = catalog Login_post "accounts.login.submit" "/login"
      (D.protected_post ~policy:"accounts.anonymous") in
  let* home, home_get = catalog Redirect_get "accounts.home" "/account"
      (D.protected_read ~meth:Get ~policy:"accounts.authenticated") in
  let* logout, logout_post = catalog Action_post "accounts.logout" "/logout"
      (D.protected_post ~policy:"accounts.authenticated") in
  let* login_target = required (B.clean_target login) in
  let* home_target = required (B.clean_target home) in
  let* login_action = required (B.login_action submit) in
  let* logout_action = required (B.action_destination logout) in
  let* login_layout = required (B.layout ~title:"Sign in" ~introduction:"Sign in to your account.") in
  let* home_layout = required (B.layout ~title:"Account" ~introduction:"You are signed in.") in
  let destinations = S.destinations ~login_target ~home_target
      ~login_form:(B.login_form login_layout login_action)
      ~logout_form:(B.action_form home_layout logout_action) in
  let* destinations = match login_flash with
    | None -> Ok destinations
    | Some S.Flash.Signed_in ->
        let* layout = required (B.layout ~title:"Account" ~introduction:"Sign-in confirmed.") in
        let form = B.action_form layout logout_action in
        Ok (S.with_login_flash destinations ~notice:S.Flash.Signed_in ~form) in
  let key = Eio.Fiber.create_key () in
  let with_frame scope run = match live with
    | None -> run ()
    | Some live -> S.enter live.server scope destinations (live.delivery scope)
        (fun service -> Eio.Fiber.with_binding key service run) in
  let bind declaration dest uses decode operation plan =
    let prepare scope input =
      let staged = Reply.stage_browser scope (fun attempt ->
        match Eio.Fiber.get key with
        | None -> Error Reply.Unavailable
        | Some service ->
            let* data = decode scope attempt input in
            let* approved = operation service scope attempt data in
            Ok (plan attempt approved)) in
      Result.map (fun ticket -> (), ticket) staged
      |> Result.map_error (fun _ -> Contract.Forbidden) in
    Http.route (Contract.bind_linked_browser declaration ~serves:(D.browser_role dest)
      ~uses ~with_frame ~prepare) select in
  let form_result attempt = function
    | S.Issued receipt -> Account_bridge.issue_plan attempt receipt
    | S.Form approved -> Account_bridge.form_plan attempt approved
    | S.Redirect approved -> Account_bridge.redirect_plan attempt approved in
  let current () = Eio.Fiber.get key in
  let* additional = extend ~with_frame ~current in
  let* recent = if recent then recent_routes ~select ~with_frame ~current else Ok [] in
  Ok ([bind login_get login [submit; login; home] S.Input.form_get S.login_form form_result;
      bind login_post submit [home] S.Input.login_post S.login Account_bridge.issue_plan;
      bind home_get home [logout] S.Input.home_get S.home Account_bridge.form_plan;
      bind logout_post logout [login] S.Input.logout_post S.logout Account_bridge.clear_plan] @ additional @ recent)

let routes_with = compose ~recent:false ~login_flash:None
let routes_with_recent = compose ~recent:true ~login_flash:None

type login_flash = S.Flash.notice = Signed_in

let routes_with_login_flash ~notice ~live ~select ~extend =
  compose ~recent:false ~login_flash:(Some notice) ~live ~select ~extend

let form_plan = Account_bridge.form_plan
let routes ~live ~select = routes_with ~live ~select ~extend:(fun ~with_frame:_ ~current:_ -> Ok [])
