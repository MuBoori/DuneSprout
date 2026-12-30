open Framework_http_internal
module H = Framework_http.Http
module D = Declaration
module B = Reply.Browser_output
module A = Account_service
module Registration = Account_registration_service
let ( let* ) = Result.bind
let checked result = Result.map_error (fun _ -> H.Invalid_declaration) result
let required option = Option.to_result ~none:H.Invalid_declaration option

let build ~live ~with_frame ~current ~select =
  let route role suffix url declaration =
    let name = "accounts.registration." ^ suffix in
    let* path = checked (Framework_core.Safe_url.of_string url) in
    let* destination = checked (D.browser_destination ~role ~name ~path) in
    let* declaration = checked (declaration ~name ~path ~policy:"accounts.anonymous") in
    Ok (destination,declaration) in
  let get = route Redirect_get in
  let post = route Action_post in
  let* request_get,request_read = get "request.form" "/register" (D.protected_read ~meth:Get) in
  let* request_post,request_submit = post "request.submit" "/register" D.protected_post in
  let* verify_get,verify_read = get "verify.form" "/verify-email" (D.protected_read ~meth:Get) in
  let* verify_post,verify_submit = post "verify.submit" "/verify-email" D.protected_post in
  let* request_action = required (B.action_destination request_post) in
  let* verify_action = required (B.action_destination verify_post) in
  let* layout = required (B.layout ~title:"Local registration" ~introduction:"Verify your email") in
  let request_form = B.recovery_request_form layout request_action in
  let verify_form = B.recovery_redeem_form layout verify_action in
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
  let request (service,admission,clock) attempt peer fields =
    let started = Eio.Time.Mono.now clock in
    let email = Account_model.Email.of_string (List.assoc "email" fields) in
    let accepted () =
      Option.iter (Eio.Time.Mono.sleep_until clock) (Mtime.add_span started Mtime.Span.(200 * ms));
      detail attempt "If registration can proceed, a verification code will be available." in
    match Admission.reserve_registration_request admission ~peer ~identifier:email with
    | Ok Admission.Admitted ->
        (* This result is private even when delivery staging is unavailable. *)
        Option.iter (fun email -> ignore (Registration.request service ~email)) email;
        accepted ()
    | Ok (Admission.Exhausted _) | Error _ -> accepted () in
  let verify (service,admission,_) attempt peer fields =
    let invalid () = detail attempt "The verification code or password is invalid." in
    let* decision = Admission.reserve_registration_verify admission ~peer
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
              match Registration.verify service ~token:code ~password with
              | Ok true -> detail attempt "Email verified. You can now sign in."
              | Ok false -> invalid ()
              | Error _ -> Error Reply.Unavailable in
  Ok [
    bind request_read request_get [request_post] (form request_form);
    bind request_submit request_post [] (submit ~expected:["email"] request);
    bind verify_read verify_get [verify_post] (form verify_form);
    bind verify_submit verify_post [] (submit ~expected:["code";"password";"confirm"] verify);
  ]

let routes ~service ~admission ~clock =
  build ~live:(Some (service,admission,clock))

let routes_offline ~with_frame ~current ~select =
  build ~live:None ~with_frame ~current ~select
