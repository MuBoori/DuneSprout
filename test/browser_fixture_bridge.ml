open Framework_http_internal
module C = Browser_fixture_contract

let issue_plan attempt receipt =
  let scope, delivery, target, session, csrf = C.checked_issue attempt receipt in
  Reply.after_confirmed_issue attempt (Browser_fixture_adapter.issue scope delivery target session csrf)

let clear_plan attempt receipt =
  let scope, target = C.checked_clear attempt receipt in
  Reply.after_confirmed_clear attempt (fun () ->
    Scope.check_writing scope;
    Ok (C.B.cleared_redirect target))
