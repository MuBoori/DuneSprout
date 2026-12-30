open Framework_http_internal
module C = Browser_fixture_contract
module B = Reply.Browser_output
module Controller = Browser_fixture_controller
module Crypto = Framework_crypto
module Bootstrap = Framework_crypto_bootstrap

let with_runtime ~domain_mgr run = Bootstrap.with_runtime ~domain_mgr run

let delivery runtime scope : C.delivery =
  let session_cookie_value (token : C.session) =
    Scope.check_writing scope;
    let wire = Bootstrap.Provisioning.token_to_wire runtime token in
    Scope.check_writing scope;
    Result.bind wire (fun bytes -> Option.to_result ~none:Crypto.Error.Crypto_failure (B.session_value bytes)) in
  let csrf_value (token : C.csrf) =
    Scope.check_writing scope;
    let wire = Bootstrap.Provisioning.token_to_wire runtime token in
    Scope.check_writing scope;
    Result.bind wire (fun bytes -> Option.to_result ~none:Crypto.Error.Crypto_failure (B.csrf_value bytes)) in
  {session_cookie_value; csrf_value}

let target, login, edit =
  let destination role name path =
    let path = Result.get_ok (Framework_core.Safe_url.of_string path) in
    Result.get_ok (Declaration.browser_destination ~role ~name ~path) in
  let layout = Option.get (B.layout ~title:"Fixture" ~introduction:"Private delivery") in
  Option.get (B.clean_target (destination Redirect_get "fixture.detail" "/detail")),
  B.login_form layout (Option.get (B.login_action (destination Login_post "fixture.login" "/login"))),
  B.edit_form layout (Option.get (B.edit_action (destination Edit_post "fixture.edit" "/edit")))

let issue_redirect = C.Issue (Location target)
let issue_form = C.Issue (Form login)
let clear = C.Clear target
let redirect = C.Redirect target
let projection value = Option.get (B.projection value)
let read value =
  let layout = Option.get (B.layout ~title:"Detail" ~introduction:"Private delivery") in
  C.Read (B.private_detail layout (projection value))
let form result value = C.Clean_form (result, edit (projection value))

let scoped_mint scope create =
  Reply.check_browser_entry scope;
  let result = create () in
  Reply.check_browser_entry scope;
  result

let route runtime ~name ~path ?(delivery = delivery runtime)
    ?(mint_session = fun () -> Crypto.Token.create runtime C.Session.value)
    ?(mint_csrf = fun () -> Crypto.Token.create runtime C.Csrf.value) ?(outcome = C.Confirmed)
    ?(choice = Controller.Approved) ?(on_attempt = ignore) ?(on_candidates = fun _ _ -> ()) action =
  let path = Result.get_ok (Framework_core.Safe_url.of_string path) in
  let declaration = Result.get_ok (Declaration.protected_read ~name ~meth:Get ~path ~policy:"fixture") in
  let with_frame scope run =
    match scoped_mint scope mint_session with
    | Error _ -> Reply.text ~status:503 "Service unavailable"
    | Ok predecessor ->
        C.with_frame scope action ~predecessor ~delivery:(delivery scope) ~outcome ~on_attempt run in
  let prepare scope _ =
    let mint create = Result.map_error (fun _ -> Reply.Unavailable) (scoped_mint scope create) in
    let ( let* ) = Result.bind in
    let approved = C.stage scope (fun attempt ->
      match action with
      | C.Issue _ ->
          let* session = mint mint_session in
          let* csrf = mint mint_csrf in
          on_candidates session csrf;
          let* receipt = C.issue scope attempt session csrf in
          Ok (Browser_fixture_bridge.issue_plan attempt receipt)
      | C.Clear _ ->
          let* receipt = C.clear scope attempt in
          Ok (Browser_fixture_bridge.clear_plan attempt receipt)
      | C.Read document -> Ok (Reply.unchanged_cookies attempt (fun () ->
          Scope.check_writing scope; Ok (B.private_read document)))
      | C.Redirect target -> Ok (Reply.unchanged_cookies attempt (fun () ->
          Scope.check_writing scope; Ok (B.clean_redirect target)))
      | C.Clean_form (result, document) ->
          let* csrf = mint mint_csrf in
          Ok (Reply.unchanged_cookies attempt
            (Browser_fixture_adapter.form scope (C.scoped_delivery scope) result document csrf))) in
    Ok (Result.to_option approved, choice) in
  Framework_http.Http.route (Contract.bind_browser declaration ~with_frame ~prepare) Controller.select

let application runtime =
  let bind = route runtime in
  let projection = "fixture-projection<&\"" in
  Result.get_ok (Contract.create [
    bind ~name:"issue" ~path:"/issue" issue_redirect;
    bind ~name:"issue.form" ~path:"/issue-form" issue_form;
    bind ~name:"clear" ~path:"/clear" clear;
    bind ~name:"detail" ~path:"/detail" (read projection);
    bind ~name:"ready" ~path:"/ready" (form Ready projection);
    bind ~name:"invalid" ~path:"/invalid" (form Validation_failed projection);
    bind ~name:"conflict" ~path:"/conflict" (form Revision_conflict projection);
    bind ~name:"redirect" ~path:"/redirect" redirect;
    bind ~name:"plain" ~path:"/plain" ~choice:Public issue_form;
    bind ~name:"rollback" ~path:"/rollback" ~choice:Public ~outcome:Rolled_back issue_redirect;
    bind ~name:"unknown" ~path:"/unknown" ~choice:Public ~outcome:Unknown clear])
