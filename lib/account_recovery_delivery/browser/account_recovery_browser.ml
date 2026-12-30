open Framework_http_internal
module H = Framework_http.Http
module D = Declaration
module B = Reply.Browser_output
module A = Account_service
module Recovery = Account_recovery_delivery
let ( let* ) = Result.bind
let checked result = Result.map_error (fun _ -> H.Invalid_declaration) result
let required option = Option.to_result ~none:H.Invalid_declaration option

let build ~live ~with_frame ~current ~select =
  let route role suffix url declaration =
    let name = "accounts.recovery." ^ suffix in
    let* path = checked (Framework_core.Safe_url.of_string url) in
    let* destination = checked (D.browser_destination ~role ~name ~path) in
    let* declaration = checked (declaration ~name ~path ~policy:"accounts.anonymous") in
    Ok (destination,declaration) in
  let get = route Redirect_get in
  let post = route Action_post in
  let* request_get,request_read = get "request.form" "/forgot-password" (D.protected_read ~meth:Get) in
  let* request_post,request_submit = post "request.submit" "/forgot-password" D.protected_post in
  let* redeem_get,redeem_read = get "redeem.form" "/reset-password" (D.protected_read ~meth:Get) in
  let* redeem_post,redeem_submit = post "redeem.submit" "/reset-password" D.protected_post in
  let* request_action = required (B.action_destination request_post) in
  let* redeem_action = required (B.action_destination redeem_post) in
  let* layout = required (B.layout ~title:"Local account recovery" ~introduction:"Password reset") in
  let request_form = B.recovery_request_form layout request_action in
  let redeem_form = B.recovery_redeem_form layout redeem_action in
  let detail attempt text =
    let* value = Option.to_result ~none:Reply.Unavailable (B.projection text) in
    Ok (Reply.unchanged_cookies attempt (fun () -> Ok (B.private_read (B.private_detail layout value)))) in
  let bind declaration destination uses prepare =
    let stage scope input =
      Reply.stage_browser scope (fun attempt ->
        match live,current () with
        | Some live,Some account -> prepare live account scope attempt input
        | _ -> Error Reply.Unavailable)
      |> Result.map (fun response -> (),response)
      |> Result.map_error (fun _ -> Contract.Forbidden) in
    H.route (Contract.bind_linked_browser declaration ~serves:(D.browser_role destination)
      ~uses ~with_frame ~prepare:stage) select in
  let form document _ account scope attempt input =
    let* input = A.Input.recipient_read scope attempt input in
    let* form = A.Recovery.form account scope attempt input document in
    Ok (Account_browser.form_plan attempt form) in
  let submit ~expected operation live account scope attempt input =
    let* input = A.Input.recovery_post ~expected scope attempt input in
    A.Recovery.submit account scope attempt input (operation live attempt) in
  let request (request,_,admission,clock) attempt peer fields =
    let started = Eio.Time.Mono.now clock in
    let email = Account_model.Email.of_string (List.assoc "email" fields) in
    let accepted () =
      Option.iter (Eio.Time.Mono.sleep_until clock) (Mtime.add_span started Mtime.Span.(200 * ms));
      detail attempt "If the account is eligible, a reset code will be available." in
    match Admission.reserve_recovery_request admission ~peer ~identifier:email with
    | Ok Admission.Admitted ->
        (* This result is private even when delivery staging is unavailable. *)
        Option.iter (fun email -> ignore (request ~email)) email;
        accepted ()
    | Ok (Admission.Exhausted _) | Error _ -> accepted () in
  let redeem (_,redeem,admission,_) attempt peer fields =
    let invalid () = detail attempt "The reset code or new password is invalid." in
    let* decision = Admission.reserve_recovery_redeem admission ~peer
      |> Result.map_error (fun _ -> Reply.Unavailable) in
    match decision with
    | Admission.Exhausted _ -> invalid ()
    | Admission.Admitted ->
        let code = List.assoc "code" fields in
        let password = List.assoc "password" fields in
        let confirmation = List.assoc "confirm" fields in
        if password <> confirmation || String.length password < 12 then invalid ()
        else
          match Framework_crypto.Password.input password with
          | Error _ -> invalid ()
          | Ok password ->
              match redeem ~token:code ~password with
              | Ok true -> detail attempt "Password updated. Sign in again."
              | Ok false -> invalid ()
              | Error _ -> Error Reply.Unavailable in
  Ok [
    bind request_read request_get [request_post] (form request_form);
    bind request_submit request_post [] (submit ~expected:["email"] request);
    bind redeem_read redeem_get [redeem_post] (form redeem_form);
    bind redeem_submit redeem_post [] (submit ~expected:["code";"password";"confirm"] redeem);
  ]


let routes ~service ~admission ~clock =
  build ~live:(Some (Recovery.request service, Recovery.redeem service, admission, clock))

let producer_routes ~service ~admission ~clock =
  build ~live:(Some (Recovery.request_producer service, Recovery.redeem_producer service, admission, clock))

let routes_offline ~with_frame ~current ~select =
  build ~live:None ~with_frame ~current ~select
