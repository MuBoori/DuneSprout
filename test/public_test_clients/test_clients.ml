module H = Framework_test_http
module C = Framework_test_console
module App = Framework_http.Http
module J = Framework_core.Json_api
module Cli = Framework_console

let path s = Result.get_ok (Framework_core.Safe_url.of_string s)
let get where = function Ok value -> value | Error _ -> failwith ("test client assertion failed: " ^ where)

let account env ~port ~email ~password =
  get "owned account client" (H.with_loopback ~net:(Eio.Stdenv.net env)
    ~clock:(Eio.Stdenv.mono_clock env) ~port (fun client ->
      let anonymous = H.session client and session = H.session client in
      let signin = path "/login" and home = path "/account" in
      let check_status session path status =
        get "account status" (H.expect_status (get "account request" (H.get session path)) status) in
      check_status anonymous home 403;
      let session_name = "fw-dev-session" and csrf = "fw-dev-csrf" in
      let cookies response cleared =
        let cookie : H.cookie = {http_only=true; secure=false; same_site=Some H.Lax; cleared} in
        get "session cookie" (H.expect_cookie response ~name:session_name (Some cookie));
        get "csrf cookie" (H.expect_cookie response ~name:csrf (Some cookie)) in
      let form = get "issue account form" (H.get session signin) in
      cookies form false;
      get "form redirect" (H.expect_redirect form ~status:303 signin);
      assert (H.has_cookie session csrf && not (H.has_cookie anonymous csrf));
      check_status session home 403;
      let fields = ["email",email; "password",password] in
      let invalid = get "missing CSRF request" (H.post_form session signin fields) in
      get "missing CSRF denied" (H.expect_status invalid 403);
      get "fixed CSRF error" (H.expect_text invalid "Forbidden");
      let signed_in = get "sign in request" (H.post_form ~csrf_cookie:csrf session signin fields) in
      get "sign in redirect" (H.expect_redirect signed_in ~status:303 home);
      cookies signed_in false;
      check_status anonymous home 403;
      check_status session home 200;
      let logout = get "logout request" (H.post_form ~csrf_cookie:csrf session (path "/logout") []) in
      get "logout redirect" (H.expect_redirect logout ~status:303 signin);
      cookies logout true;
      assert (not (H.has_cookie session session_name) && not (H.has_cookie session csrf));
      check_status session home 403))

let cancel_pending callback when_ready =
  let context, wake = Eio.Promise.create () in
  Eio.Fiber.both
    (fun () ->
      match Eio.Cancel.sub (fun cancellation ->
        Eio.Promise.resolve wake cancellation;
        callback ()) with
      | exception Eio.Cancel.Cancelled Exit -> ()
      | _ -> failwith "parent cancellation did not propagate")
    (fun () -> when_ready (); Eio.Cancel.cancel (Eio.Promise.await context) Exit)

let application env =
  let net = Eio.Stdenv.net env and clock = Eio.Stdenv.mono_clock env in
  let entered, enter = Eio.Promise.create () and drained, drain = Eio.Promise.create () in
  let route name target handler =
    let declaration = get "fixture route"
      (App.public_get ~name ~path:(path target)
        ~reason:"test fixture") in
    App.route declaration handler in
  let json =
    let resource = get "fixture resource" (J.resource ~type_:"fixtures" ~id:Fun.id []) in
    App.json_api (get "fixture JSON" (J.one resource "1")) in
  let group = get "group" (App.Route_group.make ~name:"search" ~prefix:(path "/search") ()) in
  let pages = get "page declaration" (App.Route_group.public_paged_get group ~name:"pages"
      ~path:(path "/pages") ~reason:"test fixture" ~default_per_page:5) in
  let cursors = get "cursor declaration" (App.Route_group.public_cursor_get group ~name:"next"
      ~path:(path "/next") ~reason:"test fixture") in
  let resource = get "query resource" (J.resource ~type_:"fixtures" ~id:Fun.id []) in
  let unpaged = get "unpaged JSON API" (App.public_json_api_get ~name:"api.unpaged"
      ~path:(path "/api/list") ~reason:"test fixture" ~resource) in
  let api = get "paged JSON API" (App.public_paged_json_api_get ~name:"api.pages"
      ~path:(path "/api") ~reason:"test fixture" ~default_per_page:1 ~max_per_page:4 ~resource) in
  let page_route = App.route pages (fun () (input:App.page_input) ->
    App.text (Printf.sprintf "%d/%d" input.page input.per_page)) in
  let cursor_route = App.route cursors (fun () token ->
    App.text (Option.fold ~none:"first" ~some:Framework_core.Cursor_token.to_string token)) in
  let app = get "fixture app" (App.create [
    page_route; cursor_route; App.route unpaged (fun () _ -> json); App.route api (fun () request ->
      let id = Printf.sprintf "%d-%d" (J.Paged.page request) (J.Paged.per_page request) in
      App.json_api (get "paged document" (J.one resource id)));
    route "test.home" "/" (fun () () -> App.text "public fixture");
    route "test.json" "/json" (fun () () -> json);
    route "test.redirect" "/redirect" (fun () () -> Option.get (App.Redirect.to_local (path "/")));
    route "test.no-content" "/no-content" (fun () () -> App.text ~status:204 "suppress me");
    route "test.not-modified" "/not-modified" (fun () () -> App.text ~status:304 "suppress me");
    route "test.large" "/large" (fun () () -> App.text (String.make 262_145 'x'));
    route "test.slow" "/slow" (fun () () ->
      Eio.Promise.resolve enter ();
      Fun.protect ~finally:(fun () -> Eio.Promise.resolve drain ()) Eio.Fiber.await_cancel)
  ]) in
  let named_page registry name = App.url_for_paged_get registry ~name ~page:10000 ~per_page:100 in
  let token = get "token" (Framework_core.Cursor_token.of_string "-_8") in
  let named_cursor registry name = App.url_for_cursor_get registry ~name token in
  let page = Option.get (named_page app "search.pages") and cursor = Option.get (named_cursor app "search.next") in
  List.iter (fun invalid -> assert (Result.is_error (Framework_core.Cursor_token.of_string invalid)))
    ["a&x=y"; "/outside"; "AA=="; "%2f"; "A"; String.make 1537 'A'];
  let reordered = get "reordered query routes" (App.create [cursor_route; page_route]) in
  assert (named_page reordered "search.pages" = Some page && named_cursor reordered "search.next" = Some cursor);
  assert (page = path "/search/pages?page=10000&per_page=100" && cursor = path "/search/next?cursor=-_8");
  assert (get "endpoint link" (App.page_link pages ~page:10000 ~per_page:100) = page);
  assert (App.cursor_link cursors token = cursor);
  assert (App.url_for_get app ~name:"search.pages" = Some (path "/search/pages"));
  assert (App.Redirect.to_local page = None && App.Redirect.to_local cursor = None);
  List.iter (fun name -> assert (named_page app name = None && named_cursor app name = None))
    ["api.pages"; "test.home"; "search.missing"; "https://example.test/"; "search.pages?x=1"];
  assert (named_page app "search.next" = None && named_cursor app "search.pages" = None);
  List.iter (fun (page,per_page) ->
    assert (App.url_for_paged_get app ~name:"search.pages" ~page ~per_page = None))
    [0,1; 1,0; 10001,1; 1,101];
  let replacement = get "different compiled application" (App.create [
    route "search.pages" "/elsewhere" (fun () () -> App.text "different route")]) in
  assert (named_page replacement "search.pages" = None && named_cursor replacement "search.next" = None);
  let api_link registry name page per_page =
    App.url_for_paged_json_api_get registry ~name ~page ~per_page in
  let api_url = Option.get (api_link app "api.pages" 10000 4) in
  assert (api_url = path "/api?page%5Bnumber%5D=10000&page%5Bsize%5D=4");
  assert (api_link replacement "api.pages" 1 1 = None && App.Redirect.to_local api_url = None);
  List.iter (fun (page,size) -> assert (api_link app "api.pages" page size = None))
    [0,1; 10001,1; 1,0; 1,5];
  List.iter (fun name -> assert (api_link app name 1 1 = None))
    ["api.unpaged"; "test.home"; "search.pages"; "search.next"; "missing"; "//example.test/api"];
  get "compiled route" (H.expect_route app ~name:"test.json" ~meth:App.Get (path "/json"));
  let escaped = get "local fixture startup" (H.with_app ~net ~clock ~request_timeout:1. app (fun client ->
    let session = H.session client in
    List.iter (fun (url,expected) ->
      let reply = get "named query GET" (H.get session url) in
      get "named query status" (H.expect_status reply 200);
      get "named query body" (H.expect_text reply expected)) [page,"10000/100"; cursor,"-_8"];
    let paged_document = get "named JSON:API page" (H.get ~json_api:true session api_url) in
    get "paged status" (H.expect_status paged_document 200);
    get "paged result" (H.expect_json paged_document
      (`Assoc ["data",`Assoc ["id",`String "10000-4"; "type",`String "fixtures"]]));
    let response = get "home request" (H.get session (path "/")) in
    get "home status" (H.expect_status response 200);
    get "home text" (H.expect_text response "public fixture");
    assert (H.expect_text response "private canary" = Error H.Body_mismatch);
    let document = get "JSON request" (H.get ~json_api:true session (path "/json")) in
    get "JSON content type" (H.expect_media_type document "application/vnd.api+json");
    get "JSON structure" (H.expect_json document
      (`Assoc ["data",`Assoc ["id",`String "1"; "type",`String "fixtures"]]));
    let redirect = get "redirect request" (H.get session (path "/redirect")) in
    get "redirect status and target" (H.expect_redirect redirect ~status:302 (path "/"));
    let missing = get "not found request" (H.get session (path "/missing")) in
    get "not found status" (H.expect_status missing 404);
    get "not found text" (H.expect_text missing "Not found");
    let head = get "HEAD request" (H.head session (path "/")) in
    get "HEAD status" (H.expect_status head 405);
    get "HEAD suppresses body" (H.expect_text head "");
    List.iter (fun (target,status) ->
      let response = get "framework bodyless response" (H.get session (path target)) in
      get "framework bodyless status" (H.expect_status response status);
      get "framework bodyless bytes" (H.expect_text response ""))
      ["/no-content",204; "/not-modified",304];
    assert (H.get session (path "/large") = Error H.Too_large);
    cancel_pending (fun () -> H.get session (path "/slow")) (fun () ->
      Eio.Promise.await entered;
      assert (H.get session (path "/") = Error H.Busy));
    Eio.Promise.await drained;
    get "session after cancel" (H.expect_status (get "request after cancel" (H.get session (path "/"))) 200);
    session)) in
  assert (H.get escaped (path "/") = Error H.Closed)

let wire_fixture env respond f =
  let net = Eio.Stdenv.net env and clock = Eio.Stdenv.mono_clock env in
  Eio.Switch.run @@ fun sw ->
  let socket = Eio.Net.listen ~sw ~backlog:1 net (`Tcp (Eio.Net.Ipaddr.V4.loopback,0)) in
  let port = match Eio.Net.listening_addr socket with `Tcp (_,port) -> port | _ -> assert false in
  Eio.Fiber.fork_daemon ~sw (fun () ->
    Eio.Switch.run (fun connection ->
      let flow,_ = Eio.Net.accept ~sw:connection socket in
      let input = Eio.Buf_read.of_flow ~max_size:4096 flow in
      let rec read_head () = if Eio.Buf_read.line input <> "" then read_head () in
      read_head ();
      respond flow input);
    `Stop_daemon);
  get "raw listener fixture" (H.with_loopback ~net ~clock ~port f)

let malformed_http env =
  let check response expected =
    wire_fixture env (fun flow _ -> Eio.Flow.copy_string response flow) (fun client ->
      let session = H.session client in
      assert (H.get session (path "/") = Error expected);
      assert (not (H.has_cookie session "owner"))) in
  check ("HTTP/1.1 200 OK\r\nContent-Length: 0\r\n"
    ^ "Set-Cookie: owner=identity-secret; HttpOnly; Path=/\r\n"
    ^ "Set-Cookie: second=other-secret; Path=/; Domain=elsewhere.example\r\n\r\n") H.Invalid_response;
  check "HTTP/1.1 200 OK\r\nContent-Length: 0\r\nContent-Length: 0\r\n\r\n" H.Invalid_response

let bodyless_http env =
  let exchange ~head reply assert_result =
    wire_fixture env (fun flow _ -> Eio.Flow.copy_string reply flow) (fun client ->
      let session = H.session client in
      let result = if head then H.head session (path "/") else H.get session (path "/") in
      assert_result result) in
  let refuse ?(head=false) reply =
    exchange ~head reply (fun result -> assert (result=Error H.Invalid_response)) in
  let accept ?(head=false) status reply =
    exchange ~head reply (fun result ->
      let response = get "bodyless framing" result in
      get "bodyless status" (H.expect_status response status);
      get "bodyless bytes" (H.expect_text response "")) in
  refuse "HTTP/1.1 204 No Content\r\nContent-Length: 1\r\n\r\nx";
  refuse "HTTP/1.1 204 No Content\r\nContent-Length: 0\r\n\r\n";
  refuse ~head:true "HTTP/1.1 204 No Content\r\nContent-Length: 0\r\n\r\n";
  refuse "HTTP/1.1 204 No Content\r\n\r\nx";
  refuse "HTTP/1.1 304 Not Modified\r\nContent-Length: 1\r\n\r\nx";
  refuse "HTTP/1.1 304 Not Modified\r\n\r\nx";
  refuse "HTTP/1.1 304 Not Modified\r\nContent-Length: 12\r\nContent-Length: 12\r\n\r\n";
  refuse "HTTP/1.1 200 OK\001\r\nContent-Length: 0\r\n\r\n";
  refuse ~head:true "HTTP/1.1 200 OK\r\nContent-Length: 1\r\n\r\nx";
  accept 204 "HTTP/1.1 204 No Content\r\n\r\n";
  accept 304 "HTTP/1.1 304 Not Modified\r\n\r\n";
  accept 304 "HTTP/1.1 304 Not Modified\r\nContent-Length: 12\r\n\r\n";
  accept ~head:true 304 "HTTP/1.1 304 Not Modified\r\nContent-Length: 12\r\n\r\n";
  accept ~head:true 200 "HTTP/1.1 200 OK\r\nContent-Length: 12\r\n\r\n"

let peer_close env =
  let waiting, wait = Eio.Promise.create () and closed, close = Eio.Promise.create () in
  let clock = Eio.Stdenv.mono_clock env in
  wire_fixture env (fun _ input ->
    Eio.Promise.resolve wait ();
    assert (Eio.Buf_read.at_end_of_input input);
    Eio.Promise.resolve close ()) (fun client ->
      let session = H.session client in
      cancel_pending (fun () -> H.get session (path "/")) (fun () -> Eio.Promise.await waiting);
      Eio.Time.Timeout.run_exn (Eio.Time.Timeout.seconds clock 2.) (fun () -> Eio.Promise.await closed))

let console_child () =
  let open Cmdliner in
  let refusal = Arg.(value & flag & info ["fail"]) in
  let command = get "command name" (Cli.command_name "fixture") in
  let stream channel value = output_string channel value; flush channel; Ok () in
  let terminal = Cli.streams ~stdout:(stream stdout) ~stderr:(stream stderr) () in
  let term = Cli.term ~command ~terminal ~hooks:Cli.no_scope ~mode:(fun _ -> Cli.Json)
      ~input:(fun _ -> Cli.No_input) refusal (fun context refused () ->
    Cli.diagnostic context "fixture diagnostic\n";
    if refused then Error (get "failure definition"
      (Cli.failure ~status:7 ~code:"fixture_refused" ~message:"Fixture refused"))
    else Ok (Cli.success ~text:"done" (`Bool true))) in
  let command = Cmd.v (Cmd.info "fixture") term in
  exit (Cmd.eval' ~argv:(Array.sub Sys.argv 1 (Array.length Sys.argv - 1)) command)

let console env executable =
  let clock = Eio.Stdenv.mono_clock env in
  let create executable = C.program ~mgr:(Eio.Stdenv.process_mgr env) ~clock
    ~cwd:(Eio.Stdenv.cwd env) ~executable in
  assert (create "relative-program" = Error C.Invalid_input);
  let executable = Unix.realpath executable in
  let program = get "console program" (create executable) in
  let success = get "launch winning command" (C.run program ["console"]) in
  get "CLI success code" (C.expect_exit success 0);
  get "CLI success envelope" (C.expect_json success
    (`Assoc ["schema_version",`Int 1;"operation",`String "fixture";"ok",`Bool true;"data",`Bool true]));
  get "CLI diagnostic" (C.expect_stderr success "fixture diagnostic\n");
  assert (C.expect_stdout success "private canary" = Error C.Output_mismatch);
  let failure = get "launch failing command" (C.run program ["console";"--fail"]) in
  get "CLI failure exit code" (C.expect_exit failure 7);
  get "CLI envelope error" (C.expect_error failure ~operation:"fixture" ~code:"fixture_refused");
  let parse = get "launch parser refusal" (C.run program ["console";"--unknown"]) in
  get "Cmdliner parser exit code" (C.expect_exit parse 124);
  get "Cmdliner parser stdout" (C.expect_stdout parse "");
  let supplied = "fixture-input:private-canary" in
  let echoed = get "fixture stdin" (C.run ~stdin:supplied program ["echo"]) in
  get "private stdout equality" (C.expect_stdout echoed supplied);
  assert (C.expect_stdout echoed "different fixture input" = Error C.Output_mismatch);
  assert (C.run program ["flood"] = Error C.Too_large);
  let marker = Filename.temp_file "test-client-child-" ".pid" in
  Sys.remove marker;
  Fun.protect ~finally:(fun () -> if Sys.file_exists marker then Sys.remove marker) (fun () ->
    let pid = ref None in
    cancel_pending (fun () -> C.run program ["hold";marker]) (fun () ->
      Eio.Time.Timeout.run_exn (Eio.Time.Timeout.seconds clock 3.) (fun () ->
        while not (Sys.file_exists marker) || (Unix.stat marker).st_size=0 do
          Eio.Time.Mono.sleep clock 0.01
        done);
      pid := Some (In_channel.with_open_text marker (fun channel ->
        int_of_string (Option.get (In_channel.input_line channel)))));
    match Unix.kill (Option.get !pid) 0 with
    | exception Unix.Unix_error (Unix.ESRCH,_,_) -> ()
    | _ -> failwith "fixture child survived cancellation")

let () =
  match Array.to_list Sys.argv with
  | _ :: "console" :: _ -> console_child ()
  | [_;"echo"] -> output_string stdout (really_input_string stdin 28); flush stdout
  | [_;"flood"] -> output_string stderr (String.make 65_537 'x'); flush stderr
  | [_;"hold";marker] ->
      ignore (Unix.alarm 12);
      Out_channel.with_open_text marker (fun channel -> Printf.fprintf channel "%d\n" (Unix.getpid ()));
      while true do Unix.pause () done
  | [_;"account";port] ->
      let email = read_line () in
      let password = read_line () in
      Eio_main.run (fun env -> account env ~port:(int_of_string port) ~email ~password);
      print_endline "account client verified"
  | [_;executable] ->
      Eio_main.run (fun env -> application env; malformed_http env; bodyless_http env; peer_close env; console env executable);
      print_endline "HTTP and console test clients verified"
  | _ -> invalid_arg "invalid test client fixture arguments"
