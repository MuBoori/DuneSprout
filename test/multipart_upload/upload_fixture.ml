(* Reviewed test-only composition with a private storage root. *)
open Framework_http_internal
module A = Account_service
module B = Reply.Browser_output
module D = Declaration
module G = A.Recipient
module H = Framework_http.Http
module M = Framework_core.Multipart
module Pg = Framework_db.Postgres
module Storage = Framework_storage
module Bootstrap = Framework_storage_bootstrap
let ( let* ) = Result.bind
let checked value = Result.map_error (fun _ -> H.Invalid_declaration) value
let ok = Result.get_ok

let routes ~pool ~normal ~small ~with_frame ~current =
  let policy = Option.get (M.policy ~field:"document" ~format:Utf8_text ~max_bytes:8192) in
  let* home = checked (Framework_core.Safe_url.of_string "/account") in
  let* home = checked (D.browser_destination ~role:Redirect_get ~name:"accounts.home" ~path:home) in
  let target = Option.get (B.clean_target home) in
  let endpoint suffix =
    let name = "fixture.upload." ^ suffix in
    let* path = checked (Framework_core.Safe_url.of_string ("/upload/" ^ suffix)) in
    checked (D.browser_destination ~role:Action_post ~name ~path) in
  let bind ?(decode_policy=policy) suffix provider store =
    let name = "fixture.upload." ^ suffix in
    let* path = checked (Framework_core.Safe_url.of_string ("/upload/" ^ suffix)) in
    let* declaration = checked (D.protected_post ~name ~path ~policy:"accounts.authenticated") in
    let prepare scope input =
      Reply.stage_browser scope (fun attempt ->
        let* service = Option.to_result ~none:Reply.Unavailable (current ()) in
        let* request,upload = A.Input.recipient_upload ~policy:decode_policy scope attempt input in
        G.with_change ~pool service scope attempt request (fun grant ->
          let* recipient = Result.map_error (function
            | Framework_db.Error.Not_found -> Reply.Denied
            | _ -> Reply.Unavailable)
            (G.run grant (fun work ->
              G.with_owner ~pool ~work grant (fun ~recipient_id -> Ok recipient_id))) in
          let* provider = Option.to_result ~none:Reply.Unavailable provider in
          let key = ok (Storage.Key.of_string ("account-" ^ Int64.to_string recipient)) in
          let result = Bootstrap.with_caller provider (fun caller -> store caller key upload) in
          let* () = Result.map_error (function
            | Storage.Exists -> Reply.Conflict
            | Storage.Too_large -> Reply.Body_too_large
            | _ -> Reply.Unavailable) result in
          Ok (Reply.unchanged_cookies attempt (fun () -> Ok (B.clean_redirect target)))))
      |> Result.map (fun response -> (), response)
      |> Result.map_error (fun _ -> Contract.Forbidden) in
    Ok (H.route (Contract.bind_linked_multipart declaration ~policy
      ~uses:[home] ~with_frame ~prepare) (fun () response -> response)) in
  let store = Framework_storage_handlers.create_upload in
  let* ordinary = bind "create" (Some normal) store in
  let* quota = bind "quota" (Some small) store in
  let* unavailable = bind "unavailable" None store in
  let wrong_policy = Option.get (M.policy ~field:"document" ~format:Utf8_text ~max_bytes:8191) in
  let* mismatch = bind ~decode_policy:wrong_policy "policy-mismatch" None store in
  let* cancel = bind "cancel" (Some small) (fun caller key upload ->
    let first = ref true in
    Storage.create_stream caller key (fun () ->
      if !first then (first := false; Ok (Some (M.content upload)))
      else (print_endline "STAGED"; Eio.Fiber.await_cancel ()))) in
  let* upload_action = endpoint "create" in
  let* page_path = checked (Framework_core.Safe_url.of_string "/upload") in
  let name = "fixture.upload.form" in
  let* page = checked (D.protected_read ~name ~meth:Get ~path:page_path ~policy:"accounts.authenticated") in
  let render scope input =
    Reply.stage_browser scope (fun attempt ->
      let* service = Option.to_result ~none:Reply.Unavailable (current ()) in
      let* request = A.Input.recipient_read scope attempt input in
      G.with_reader ~pool service scope attempt request (fun grant ->
        let form = Option.get (Framework_view.View.Form.multipart ~policy
          ~label:"Text document <private>" ~submit:"Upload document" ()) in
        let action = Option.get (B.named_action ~destinations:[upload_action]
          ~name:"fixture.upload.create" form) in
        let layout = Option.get (B.layout ~title:"Private upload" ~introduction:"Upload a text document") in
        let document = Option.get (B.actions_form layout ~paragraphs:[] [action]) in
        let* approved = G.approve_form grant document in
        Ok (Account_browser.form_plan attempt approved)))
    |> Result.map (fun response -> (), response)
    |> Result.map_error (fun _ -> Contract.Forbidden) in
  let page = H.route (Contract.bind_linked_browser page ~serves:D.Redirect_get
    ~uses:[upload_action] ~with_frame ~prepare:render) (fun () response -> response) in
  Ok [page; ordinary; quota; unavailable; mismatch; cancel]

let () = Eio_main.run @@ fun env ->
  if Sys.getenv_opt "FRAMEWORK_ENV" <> Some "test" then invalid_arg "owned upload fixture only";
  let stdenv = (env :> Caqti_eio.stdenv) and domain_mgr = Eio.Stdenv.domain_mgr env in
  let local user setting = ok (Pg.Config.local_runtime ~user ~uri:(Sys.getenv setting) ()) in
  let login = local "framework_account" "FRAMEWORK_ACCOUNTS_DATABASE_URL" in
  let data = local "framework_upload" "FRAMEWORK_TEST_UPLOAD_URI" in
  let storage suffix max_bytes run =
    let path = Filename.concat (Sys.getenv "FRAMEWORK_TEST_UPLOAD_ROOT") suffix in
    ok (Bootstrap.with_offload ~path ~max_bytes ~max_inflight:2 run) in
  storage "private" 8192 @@ fun normal ->
  storage "limited" 64 @@ fun small ->
  ok (Pg.with_pool ~stdenv data (fun pool ->
    ok (Account_bootstrap.with_live ~stdenv ~domain_mgr ~config:login (fun live ->
      let select () response = response in
      let declarations = ok (Account_browser.routes_with ~live:(Some live) ~select
        ~extend:(routes ~pool ~normal ~small)) in
      let app = ok (H.create declarations) in
      Eio.Switch.run @@ fun sw ->
      ignore (ok (Framework_http_bootstrap.run ~sw ~net:(Eio.Stdenv.net env)
        ~clock:(Eio.Stdenv.mono_clock env) ~port:0 ~request_timeout:3. ~keep_alive:true
        ~on_listening:(fun port -> Printf.printf "LISTENING 127.0.0.1:%d\n%!" port) app));
      Ok ()));
    Ok ()))
