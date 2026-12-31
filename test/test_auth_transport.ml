open Framework_http_internal

let path value = Result.get_ok (Framework_core.Safe_url.of_string value)
let ok = Result.get_ok
let loopback = Eio.Net.Ipaddr.V4.loopback
let frame _ run = run ()
let status wire = int_of_string (String.sub wire 9 3)
let origin port = Printf.sprintf "http://127.0.0.1:%d" port

let start ~sw env app =
  let started, notify = Eio.Promise.create () in
  Eio.Fiber.fork_daemon ~sw (fun () ->
    match Framework_http_bootstrap.run ~sw ~net:(Eio.Stdenv.net env)
        ~clock:(Eio.Stdenv.mono_clock env) ~port:0 ~on_listening:(Eio.Promise.resolve notify) app with
    | Error _ -> failwith "fixture listener refused"
    | Ok () -> `Stop_daemon);
  Eio.Promise.await started

let exchange env port ?(host = port) ?(meth = "POST") ?(target = "/form") ?(body = "") fields =
  Eio.Switch.run @@ fun sw ->
  let flow = Eio.Net.connect ~sw (Eio.Stdenv.net env) (`Tcp (loopback, port)) in
  Eio.Flow.copy_string (Printf.sprintf "%s %s HTTP/1.1\r\nHost: 127.0.0.1:%d\r\n%s\r\n%s"
    meth target host (String.concat "" (List.map (fun field -> field ^ "\r\n") fields)) body) flow;
  Eio.Buf_read.(parse_exn take_all) flow ~max_size:65536

let check_int = Alcotest.(check int)
let check_bool = Alcotest.(check bool)
let invalid_scope label f = Alcotest.check_raises label Scope.Invalid_scope f
let form_path = path "/form"
let get_decl () = ok (Declaration.browser_public_get ~name:"form" ~path:form_path ~reason:"fixture")
let post_decl () = ok (Declaration.protected_post ~name:"submit" ~path:form_path ~policy:"fixture")
let destination ?(name = "submit") ?(url = "/form") role =
  ok (Declaration.browser_destination ~role ~name ~path:(path url))
let prepare_unit _ _ = Ok ((), ())
let linked ?(with_frame = frame) ?(prepare = prepare_unit) ?(uses = []) declaration serves handle =
  Contract.route (Contract.bind_linked_browser declaration ~serves ~uses ~with_frame ~prepare) handle
let accepted () () = Reply.text "ok"

let catalog () =
  let open Declaration in
  let get target = linked ~uses:[target] (get_decl ()) Redirect_get accepted in
  let post role = linked (post_decl ()) role accepted in
  let registry routes = Result.is_ok (Contract.create routes) in
  let target = destination Action_post in
  check_bool "GET and POST share canonical path" true (registry [get target; post Action_post]);
  List.iter (fun (label, routes) -> check_bool label false (registry routes))
    ["omitted target", [get target];
     "target name", [get (destination ~name:"absent" Action_post); post Action_post];
     "target path", [get (destination ~url:"/else" Action_post); post Action_post];
     "target template", [get target; post Login_post];
     "GET role on POST", [post Redirect_get];
     "POST role on GET", [linked (get_decl ()) Login_post accepted];
     "ordinary GET is not a linked target", [linked ~uses:[destination ~name:"ordinary" Redirect_get]
       (post_decl ()) Action_post accepted;
       Contract.route (Contract.bind (ok (public_get ~name:"ordinary" ~path:form_path ~reason:"fixture"))
         ~prepare:prepare_unit) accepted]];
  check_bool "protected_read rejects POST" true
    (Result.is_error (protected_read ~meth:Post ~name:"r" ~path:form_path ~policy:"p"));
  let rejected f = match f () with exception Invalid_argument _ -> true | _ -> false in
  check_bool "ordinary POST refused at bind" true
    (rejected (fun () -> Contract.bind (post_decl ()) ~prepare:prepare_unit));
  check_bool "unlinked browser POST refused at bind" true
    (rejected (fun () -> Contract.bind_browser (post_decl ()) ~with_frame:frame ~prepare:prepare_unit));
  let module J = Framework_core.Json_api in
  let resource = ok (J.resource ~type_:"items" ~id:Fun.id []) in
  let protected_query () = ok (Declaration.protected_json_api_get ~name:"resources"
    ~path:(path "/resources") ~policy:"fixture" ~query:(J.query_contract resource)) in
  check_bool "ordinary protected query refused at bind" true
    (rejected (fun () -> Contract.bind (protected_query ()) ~prepare:prepare_unit));
  check_bool "unlinked browser protected query refused at bind" true
    (rejected (fun () -> Contract.bind_browser (protected_query ()) ~with_frame:frame ~prepare:prepare_unit));
  check_bool "linked browser query GET admitted" true
    (registry [linked (protected_query ()) Redirect_get accepted])

let ephemeral_origin_and_once env =
  let get_count = ref 0 and post_count = ref 0 and frames = ref 0 in
  let observed_cookie = ref Ingress.Absent in
  let with_frame _ run =
    incr frames;
    let reply = run () in
    invalid_scope "prepare continuation consumed" (fun () -> ignore (run ()));
    reply in
  let prepare _ input =
    incr post_count; observed_cookie := Ingress.cookie_field input;
    check_bool "original form fields" true
      (Ingress.urlencoded input ~max_bytes:7 ~max_fields:2 = Ok ["a", "1"; "a", "2"]);
    (match Ingress.direct_peer input with
     | `Tcp (ip, port) -> check_bool "accepted peer" true (ip = loopback && port > 0)
     | `Unix _ -> Alcotest.fail "unexpected peer");
    Ok ((), ()) in
  let get = linked (get_decl ()) Redirect_get (fun () () -> incr get_count; Reply.text "ok") in
  let post = linked ~with_frame ~prepare (post_decl ()) Action_post accepted in
  let head = Contract.bind (ok (Declaration.protected_read ~meth:Head ~name:"head"
    ~path:form_path ~policy:"fixture")) ~prepare:prepare_unit in
  let app = ok (Contract.create [post; Contract.route head accepted; get]) in
  check_bool "POST name has no navigation URL" true (Contract.url_for_get app ~name:"submit" = None);
  Eio.Switch.run @@ fun sw ->
  let first = start ~sw env app in
  let second = start ~sw env app in
  check_bool "simultaneous ephemeral ports" true (first <> second);
  List.iter (fun (port, other) ->
    let own = origin port and foreign = origin other in
    let call fields = status (exchange env port fields) in
    check_int "Host separately rejected" 400 (status (exchange env port ~host:other ["Origin: " ^ own]));
    let before = !post_count in
    List.iter (fun fields -> check_int "Origin rejected" 403 (call fields))
      [[]; ["Origin: null"]; ["Origin: " ^ foreign]; ["Origin: " ^ own; "Origin: " ^ own];
       ["Origin: " ^ own; "Origin: " ^ foreign]; ["Origin: " ^ own ^ "," ^ foreign];
       ["Origin: " ^ own ^ "/"]; ["Origin: HTTP" ^ String.sub own 4 (String.length own - 4)];
       ["Forwarded: host=127.0.0.1"]; ["Origin: " ^ foreign; "X-Forwarded-Host: 127.0.0.1"]];
    check_int "zero preparations for denied requests" before !post_count;
    let initial_frames = !frames in
    check_int "bare question before frame" 400 (status (exchange env port ~target:"/form?" ["Origin: " ^ own]));
    check_int "no frame" initial_frames !frames;
    check_int "own origin" 200 (status (exchange env port ~body:"a=1&a=2"
      ["Origin: \t" ^ own ^ " "; "Cookie: first"; "Cookie: second";
       "Content-Type: application/x-www-form-urlencoded"; "Content-Length: 7"]));
    check_int "one preparation" (before + 1) !post_count;
    check_bool "original duplicate cookie lines" true (!observed_cookie = Ingress.Multiple);
    check_int "explicit HEAD" 200 (status (exchange env port ~meth:"HEAD" []));
    check_int "HEAD skipped GET" 0 !get_count;
    let allow = exchange env port ~meth:"OPTIONS" [] in
    check_int "unsupported method" 405 (status allow);
    check_bool "ordered Allow" true (List.mem "allow: GET, HEAD, POST\r" (String.split_on_char '\n' allow)))
    [first, second; second, first];
  check_int "GET with no Origin" 200 (status (exchange env first ~meth:"GET" []));
  check_int "GET positive witness" 1 !get_count

let synthetic env ?(meth = "POST") ?(bound = true) ?(head_only = false) ?(body = "")
    ?(headers = ["origin", "http://127.0.0.1"]) app =
  let clock = Eio.Stdenv.mono_clock env in
  let expires = Option.get (Mtime.add_span (Eio.Time.Mono.now clock) Mtime.Span.s) in
  let peer = `Tcp (loopback, 19000) in
  let origin = Option.get (Ingress.loopback_origin (`Tcp (loopback, 80))) in
  let input = if bound then
      Ingress.make_bound ~origin ~meth ~target:"/form" ~headers ~body ~peer
    else Ingress.make ~meth ~target:"/form" ~headers ~body ~peer in
  Reply.with_listener_request ~origin ~clock ~expires @@ fun scope ->
  let result = Scope.with_handler scope (fun () -> Contract.handle app scope input) in
  let prepared = Reply.prepare scope ~head_only result in
  Reply.authorize scope prepared;
  Reply.wire prepared

let browser_admission env =
  let clock = Eio.Stdenv.mono_clock env in
  let peer = `Tcp (loopback, 19000) in
  let listener () = Option.get (Ingress.loopback_origin (`Tcp (loopback, 80))) in
  let origin = listener () in
  let frames = ref 0 and preparations = ref 0 and effects = ref 0 in
  let with_frame _ run = incr frames; run () in
  let prepare _ _ = incr preparations; Ok ((), ()) in
  let handle () () = incr effects; Reply.text "ok" in
  let app = ok (Contract.create [
    linked ~with_frame ~prepare (get_decl ()) Redirect_get handle;
    linked ~with_frame ~prepare (post_decl ()) Login_post handle]) in
  let reject label ?profile request =
    let expires = Option.get (Mtime.add_span (Eio.Time.Mono.now clock) Mtime.Span.s) in
    let run = match profile with
      | None -> Reply.with_listener_request ~origin ~clock ~expires
      | Some profile -> Reply.with_browser_request ~profile ~clock ~expires in
    run @@ fun scope ->
    let response = Scope.with_handler scope (fun () -> Contract.handle app scope request) in
    let prepared = Reply.prepare scope ~head_only:false response in
    Reply.authorize scope prepared;
    let wire = Reply.wire prepared in
    check_int label 403 (status wire.head);
    check_bool "no cookies on refusal" false
      (List.exists (String.starts_with ~prefix:"set-cookie:") (String.split_on_char '\n' wire.head)) in
  List.iter (fun meth ->
    let headers = ["origin", "http://127.0.0.1"; "x-forwarded-proto", "https";
                   "forwarded", "proto=https"; "host", "127.0.0.1"] in
    let make builder = builder ~meth ~target:"/form" ~headers ~body:"" ~peer in
    reject "no listener" (make Ingress.make);
    reject "connected peer alone" (make Ingress.make_connected);
    reject "different listener on identical address" (make (Ingress.make_bound ~origin:(listener ())));
    reject "render only" ~profile:Loopback (make (Ingress.make_bound ~origin));
    reject "protected reply with HTTP input" ~profile:Protected (make (Ingress.make_bound ~origin)))
    ["GET"; "POST"];
  reject "wrong origin before frame" (Ingress.make_bound ~origin ~meth:"POST" ~target:"/form"
    ~headers:["origin", "https://127.0.0.1"] ~body:"" ~peer);
  let expires = Option.get (Mtime.add_span (Eio.Time.Mono.now clock) Mtime.Span.s) in
  let request = Ingress.make_bound ~origin ~meth:"GET" ~target:"/form" ~headers:[] ~body:"" ~peer in
  Reply.with_listener_request ~origin:(listener ()) ~clock ~expires (fun scope ->
    ignore (Scope.with_handler scope (fun () -> Reply.with_browser_entry scope (fun () ->
      invalid_scope "cannot borrow another listener's input" (fun () ->
        Ingress.with_browser_input scope request (fun _ -> incr effects));
      Reply.text "ok"))));
  check_int "no account frames" 0 !frames;
  check_int "no preparation" 0 !preparations;
  check_int "no handler effects" 0 !effects

let scoped_form env =
  let clock = Eio.Stdenv.mono_clock env in
  let count = ref 0 and retained = ref None and result = ref None and cookie = ref Ingress.Absent in
  let max_bytes = ref 16 and max_fields = ref 2 in
  let decode input = Ingress.urlencoded input ~max_bytes:!max_bytes ~max_fields:!max_fields in
  let prepare _ input =
    incr count; retained := Some input; cookie := Ingress.cookie_field input;
    let expires = Option.get (Mtime.add_span (Eio.Time.Mono.now clock) Mtime.Span.s) in
    Scope.with_request ~clock ~expires (fun nested -> Scope.with_handler nested (fun () ->
      invalid_scope "alternate scope" (fun () -> ignore (Ingress.cookie_field input))));
    if !max_bytes < 0 || !max_bytes > 65536 || !max_fields < 0 || !max_fields > 64 then
      Alcotest.check_raises "cap validation" (Invalid_argument "invalid form limits")
        (fun () -> ignore (decode input))
    else result := Some (decode input);
    invalid_scope "decoder consumed" (fun () -> ignore (decode input));
    Ok ((), ()) in
  let handler () () =
    invalid_scope "prepare finished" (fun () -> ignore (Ingress.direct_peer (Option.get !retained)));
    Reply.text "ok" in
  let app = ok (Contract.create [linked ~prepare (post_decl ()) Login_post handler]) in
  check_int "missing provenance" 403 (status (synthetic env ~bound:false app).head);
  check_int "unbound skipped prepare" 0 !count;
  List.iter (fun addr -> check_bool "invalid listener" true (Ingress.loopback_origin addr = None))
    [`Unix "/unused"; `Tcp (loopback, 0); `Tcp (loopback, 65536); `Tcp (Eio.Net.Ipaddr.V4.any, 80)];
  let media = "application/x-www-form-urlencoded" in
  let check fields body expected_cookie expected =
    let headers = ("origin", "http://127.0.0.1") :: fields in
    check_int "accepted port 80" 200 (status (synthetic env ~headers ~body app).head);
    check_bool "cookie view" true (!cookie = expected_cookie);
    check_bool "decoded fields" true (!result = Some expected);
    invalid_scope "completed entry" (fun () -> ignore (decode (Option.get !retained))) in
  check ["content-type", media; "cookie", "a=1"] "a=+&%61=%42" (One "a=1")
    (Ok ["a", " "; "a", "B"]);
  check ["content-type", String.uppercase_ascii media ^ "; CHARSET=utf-8"] "" Absent (Ok []);
  List.iter (fun fields -> check fields "" Absent (Error Bad_media))
    [[]; ["content-type", media ^ "; charset=latin1"]; ["content-type", media ^ ";"];
     ["content-type", media; "content-type", media]; ["content-type", media ^ "; charset=UTF-8; x=y"]];
  check ["content-type", media] "x=%" Absent (Error Malformed);
  check ["content-type", media] "a&b&c" Absent (Error Too_many_fields);
  check ["content-type", media] (String.make 17 'a') Absent (Error Over_limit);
  check ["content-type", media] (String.make 16 'a') Absent (Ok [String.make 16 'a', ""]);
  max_bytes := 0; max_fields := 0;
  check ["content-type", media] "" Absent (Ok []);
  max_bytes := 65536; max_fields := 64;
  let field = String.make 65536 'x' in
  check ["content-type", media] field Absent (Ok [field, ""]);
  let fields count = String.concat "&" (List.init count (fun _ -> "a")) in
  check ["content-type", media] (fields 64) Absent (Ok (List.init 64 (fun _ -> "a", "")));
  check ["content-type", media] (fields 65) Absent (Error Too_many_fields);
  List.iter (fun (bytes, count) ->
    max_bytes := bytes; max_fields := count;
    check_int "invalid cap consumed and refused in preparation" 200 (status (synthetic env app).head))
    [-1, 1; 65537, 1; 0, -1; 0, 65];
  check_int "explicit default port rejected" 403
    (status (synthetic env ~headers:["origin", "http://127.0.0.1:80"] app).head)

let scoped_json env =
  let module J = Framework_core.Structured_json in
  let limits = J.limits ~bytes:16 () in
  let result = ref None and retained = ref None in
  let prepare _ input =
    retained := Some input;
    result := Some (Ingress.json input ~limits J.boolean);
    invalid_scope "JSON consumes shared body" (fun () ->
      ignore (Ingress.urlencoded input ~max_bytes:16 ~max_fields:2));
    Ok ((),()) in
  let app = ok (Contract.create [linked ~prepare (post_decl ()) Action_post accepted]) in
  let check media expected =
    let headers = ("origin","http://127.0.0.1") :: List.map (fun m -> "content-type",m) media in
    check_int "linked route" 200 (status (synthetic env ~headers ~body:"true" app).head);
    check_bool "JSON media/input" true (!result = Some expected);
    invalid_scope "expired JSON input" (fun () -> ignore (Ingress.json_media (Option.get !retained))) in
  check ["application/json"] (Ok true);
  check ["application/json; charset=utf-8"] (Ok true);
  check ["application/json";"application/json"] (Error Ingress.Wrong_media);
  check ["application/json; charset=utf-16"] (Error Ingress.Wrong_media);
  check [] (Error Ingress.Wrong_media)

let fixed_denials env =
  check_bool "retry bounds" true (Reply.retry_after 0 = None && Reply.retry_after 2678401 = None);
  List.iter (fun (reason, code, extra, body) ->
    let prepare scope _ =
      ignore (Reply.stage_browser scope (fun _ -> Error reason));
      Ok ((), ()) in
    let app = ok (Contract.create [linked ~prepare (get_decl ()) Redirect_get accepted]) in
    List.iter (fun head_only ->
      let wire = synthetic env ~meth:"GET" ~head_only app in
      check_int "terminal overrides plain 200" code (status wire.head);
      let retry = String.split_on_char '\n' wire.head |> List.filter (String.starts_with ~prefix:"retry-after:") in
      Alcotest.(check (list string)) "checked Retry-After" extra retry;
      check_bool "fixed no-store/no-referrer" true
        (List.for_all (fun h -> List.mem h (String.split_on_char '\n' wire.head))
         ["cache-control: no-store\r"; "referrer-policy: no-referrer\r"]);
      let vary_accept = List.mem "vary: Accept\r" (String.split_on_char '\n' wire.head) in
      check_bool "Accept variation only for media denial" (code = 406) vary_accept;
      Alcotest.(check string) "fixed body or suppressed HEAD" (if head_only then "" else body) wire.body)
      [false; true])
    [Reply.Not_acceptable, 406, [], "Not acceptable";
     Reply.Body_too_large, 413, [], "Request body too large";
     Rate_limited (Option.get (Reply.retry_after 1)), 429, ["retry-after: 1\r"], "Too many requests";
     Rate_limited (Option.get (Reply.retry_after 2678400)), 429, ["retry-after: 2678400\r"], "Too many requests"]

let () = Eio_main.run @@ fun env ->
  Alcotest.run "linked browser transport" ["transport", [
    Alcotest.test_case "ephemeral_origin_and_once" `Quick (fun () -> ephemeral_origin_and_once env);
    Alcotest.test_case "catalog" `Quick catalog;
    Alcotest.test_case "browser admission" `Quick (fun () -> browser_admission env);
    Alcotest.test_case "scoped form" `Quick (fun () -> scoped_form env);
    Alcotest.test_case "scoped JSON" `Quick (fun () -> scoped_json env);
    Alcotest.test_case "terminal denials" `Quick (fun () -> fixed_denials env)]]
