open Framework_http_internal
module B = Reply.Browser_output
let ( let* ) = Result.bind

let export scope fn token =
  Scope.check_writing scope;
  let result = fn token in
  Scope.check_writing scope;
  Result.map_error (fun _ -> Reply.Delivery_unavailable) result

let issue_plan attempt receipt =
  let scope, delivery, target, session, csrf = Account_service.issue_view attempt receipt in
  Reply.after_confirmed_issue attempt (fun () ->
    let* session = export scope delivery.session_cookie_value session in
    let* csrf = export scope delivery.csrf_value csrf in
    Ok (B.issued_redirect target (B.pair session csrf)))

let clear_plan attempt receipt =
  let scope, target = Account_service.clear_view attempt receipt in
  Reply.after_confirmed_clear attempt (fun () ->
    Scope.check_writing scope;
    Ok (B.cleared_redirect target))

let form_plan attempt approved =
  let scope, delivery, document, token = Account_service.form_view attempt approved in
  Reply.unchanged_cookies attempt (fun () ->
    let* csrf = export scope delivery.csrf_value token in
    let result = if B.has_validation_errors document then B.Validation_failed else B.Ready in
    Ok (B.clean_form result document csrf))

let redirect_plan attempt approved =
  let scope, target = Account_service.redirect_view attempt approved in
  Reply.unchanged_cookies attempt (fun () ->
    Scope.check_writing scope;
    Ok (B.clean_redirect target))
