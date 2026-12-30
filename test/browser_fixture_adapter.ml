open Framework_http_internal
open Browser_fixture_contract

let issue scope delivery target session csrf =
  let {session_cookie_value; csrf_value} = delivery in
  fun () ->
  Scope.check_writing scope;
  let session = session_cookie_value session in
  Scope.check_writing scope;
  match session with
  | Error _ -> Error Reply.Delivery_unavailable
  | Ok session ->
      let csrf = csrf_value csrf in
      Scope.check_writing scope;
      Result.map_error (fun _ -> Reply.Delivery_unavailable) csrf
      |> Result.map (fun csrf ->
        let pair = B.pair session csrf in
        match target with Location t -> B.issued_redirect t pair | Form f -> B.new_session_form f pair)

let form scope delivery result document csrf =
  let csrf_value = delivery.csrf_value in
  fun () ->
  Scope.check_writing scope;
  let value = csrf_value csrf in
  Scope.check_writing scope;
  Result.map_error (fun _ -> Reply.Delivery_unavailable) value
  |> Result.map (B.clean_form result document)
