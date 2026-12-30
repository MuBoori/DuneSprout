open Framework_http_internal
module S = Account_service
module B = Reply.Browser_output
let ( let* ) = Result.bind
let destinations =
  let dest role name path =
    let path = Result.get_ok (Framework_core.Safe_url.of_string path) in
    Result.get_ok (Declaration.browser_destination ~role ~name ~path) in
  let target name path = Option.get (B.clean_target (dest Redirect_get name path)) in
  let layout = Option.get (B.layout ~title:"Account" ~introduction:"Sign in") in
  let login = Option.get (B.login_action (dest Login_post "accounts.login.submit" "/login")) in
  let logout = Option.get (B.action_destination (dest Action_post "accounts.logout" "/logout")) in
  S.destinations ~login_target:(target "accounts.login.form" "/login")
    ~home_target:(target "accounts.home" "/account") ~login_form:(B.login_form layout login)
    ~logout_form:(B.action_form layout logout)

let invalid fn =
  match fn () with exception Scope.Invalid_scope -> true | _ -> false

let with_request ?(before_entry=fun _ -> ()) ?(on_export=fun () -> ()) clock server runtime ~path ~headers ~body ~meth prepare =
  let peer = `Tcp (Eio.Net.Ipaddr.V4.loopback, 54321) in
  let origin = Option.get (Ingress.loopback_origin peer) in
  let raw = Ingress.make_bound ~origin ~meth ~target:path ~headers ~body ~peer in
  let expires = Option.get (Mtime.add_span (Eio.Time.Mono.now clock) (Mtime.Span.(10 * s))) in
  Reply.with_browser_request ~profile:B.Loopback ~clock ~expires @@ fun scope ->
  let export narrow token =
    Scope.check_writing scope;
    on_export ();
    let* value = Framework_crypto_bootstrap.Provisioning.token_to_wire runtime token in
    Scope.check_writing scope;
    Option.to_result ~none:Framework_crypto.Error.Invalid_input (narrow value) in
  let delivery : S.delivery = {session_cookie_value = (fun token -> export B.session_value token);
    csrf_value = (fun token -> export B.csrf_value token)} in
  let response = Scope.with_handler scope (fun () -> before_entry scope; Reply.with_browser_entry scope (fun () ->
    S.enter server scope destinations delivery (fun service ->
      Ingress.with_browser_input scope raw (fun input ->
        match Reply.stage_browser scope (fun attempt -> prepare service scope attempt input) with
        | Ok reply -> reply | Error _ -> Reply.text "alternate")))) in
  let prepared = Reply.prepare scope ~head_only:false response in
  Reply.authorize scope prepared;
  Reply.wire prepared

let plan_form attempt form =
  let scope, delivery, document, csrf = S.form_view attempt form in
  Reply.unchanged_cookies attempt (fun () ->
    Scope.check_writing scope;
    let* value = Result.map_error (fun _ -> Reply.Delivery_unavailable) (delivery.csrf_value csrf) in
    Ok (B.clean_form Ready document value))

let plan attempt = function
  | S.Issued issue ->
      let scope, delivery, target, token, csrf = S.issue_view attempt issue in
      Reply.after_confirmed_issue attempt (fun () ->
        Scope.check_writing scope;
        let get r = Result.map_error (fun _ -> Reply.Delivery_unavailable) r in
        let* token = get (delivery.session_cookie_value token) in
        let* csrf = get (delivery.csrf_value csrf) in
        Ok (B.issued_redirect target (B.pair token csrf)))
  | S.Form form -> plan_form attempt form
  | S.Redirect redirect ->
      let scope, target = S.redirect_view attempt redirect in
      Reply.unchanged_cookies attempt (fun () -> Scope.check_writing scope; Ok (B.clean_redirect target))

(* Fixed disposable cross-process vector: 32 zero bytes under each purpose. *)
let vector = String.make 43 'A'
let pair = "fw-dev-session=" ^ vector ^ "; fw-dev-csrf=" ^ vector
let clean_target =
  let path = Result.get_ok (Framework_core.Safe_url.of_string "/login") in
  Option.get (B.clean_target (Result.get_ok
    (Declaration.browser_destination ~role:Redirect_get ~name:"accounts.login.form" ~path)))

let decoder_cases clock server runtime =
  let media = "application/x-www-form-urlencoded" in
  let run ?(cookies=["cookie",pair]) ?(content_type=media) ?(logout=false) body =
    let headers = ("content-type",content_type) :: cookies in
    let wire = with_request clock server runtime ~headers ~body ~meth:"POST"
        ~path:(if logout then "/logout" else "/login") (fun _ scope attempt input ->
      let decode () = if logout then Result.map ignore (S.Input.logout_post scope attempt input)
                      else Result.map ignore (S.Input.login_post scope attempt input) in
      let* () = decode () in
      assert (invalid decode);
      Ok (Reply.unchanged_cookies attempt (fun () -> Ok (B.clean_redirect clean_target)))) in
    List.nth (String.split_on_char ' ' wire.head) 1 in
  let token = "_token=" ^ vector in
  let valid = "email=A%40B.C&password=%00%2b&" ^ token in
  let cases = [
    run valid, "303"; run ~logout:true token, "303";
    run (String.make 4097 'x'), "413"; run ~cookies:[] (String.make 4097 'x'), "403";
    run ~content_type:"text/plain" (String.make 4097 'x'), "422";
    run (valid ^ "&x=1"), "422"; run "email=a&password=x", "403";
    run "_token=x&email=a%40b.c&email=a%40b.c", "422";
    run "_token=x&pass%77ord=x&password=y", "422";
    run "_token=x&email=a%40b.c&unknown=x", "422";
    run "_token=x&_token=y&unknown=x", "403";
    run "email=a%40b.c&email=b%40b.c", "403";
    run (token ^ "&%5ftoken=" ^ vector), "403"; run "email=&password=&_token=x", "403";
    run ("email=a&password=x&" ^ token), "422";
    run ("email=a%40b.c&password=&" ^ token), "422";
    run ("email=a%40b.c&password=" ^ String.make 1025 'a' ^ "&" ^ token), "422";
    run ("email=a%40b.c&password=" ^ String.make 1024 'a' ^ "&" ^ token), "303";
    run ("e%6dail=a%40b.c&email=a%40b.c&" ^ token), "422";
    run ("unknown=x&password=y&" ^ token), "422"; run "bad=%", "422";
    run ~logout:true (token ^ "&extra=x"), "422";
    run ~cookies:["cookie",pair; "cookie",pair] valid, "403";
    run ~cookies:["cookie",pair ^ "; __Host-fw-session=" ^ vector] valid, "403";
    run ~cookies:["cookie",pair ^ "; a=1; a=2"] valid, "403";
    run ~cookies:["cookie",pair ^ "; a=1,2"] valid, "403";
    run ~cookies:["cookie",pair ^ "; bad"] valid, "403";
    run ~cookies:["cookie",pair ^ "; x=" ^ String.make 4096 'a'] valid, "403";
    run ~cookies:["cookie",String.concat "; " (pair :: List.init 31 (fun i -> string_of_int i ^ "=x"))] valid, "403";
    run ~cookies:["cookie","fw-dev-session=" ^ vector] valid, "403";
    run ~cookies:["cookie",pair ^ "; ordinary=123"] valid, "303";
  ] in
  match List.find_opt (fun (actual, expected) -> actual <> expected) cases with
  | None -> "PASS" | Some (actual, expected) -> "STATUS " ^ actual ^ " EXPECTED " ^ expected

(* Intercept the actual Eio fork of the provider's dedicated worker. The
   operation is parked inside the unmodified Token call, immediately before
   dispatch. Forward exactly the same effect/continuation after the probe. *)
let observe_provider_calls probe fn =
  let open Effect.Deep in
  let worker_slots bt =
    match Printexc.backtrace_slots bt with
    | None -> []
    | Some slots -> Array.to_list slots |> List.filter_map Printexc.Slot.name in
  match_with fn () {
    retc = Fun.id; exnc = raise;
    effc = (fun (type a) (op : a Effect.t) -> match op with
      | Eio.Private.Effects.Fork _ -> Some (fun (k : (a, _) continuation) ->
          match
            let slots = worker_slots (get_callstack k 48) in
            if List.exists (String.starts_with ~prefix:"Framework_crypto_internal__Worker.run_with_probe") slots
            then probe slots;
            Effect.perform op
          with
          | value -> continue k value
          | exception ex -> discontinue k ex)
      | _ -> None)
  }

let observe_token_calls probe = observe_provider_calls (fun _ -> probe ())
