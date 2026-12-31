open Framework_http
open Framework_http_internal

let ok = function Ok x -> x | Error _ -> Alcotest.fail "unexpected declaration error"
let url s = ok (Framework_core.Safe_url.of_string s)
let response () () = Http.text "ok"
let public name path = ok (Http.public_get ~name ~path:(url path) ~reason:"fixture")
let protected ?(meth = Declaration.Get) name path prepare handler =
  let declaration = ok (Declaration.protected_read ~meth ~name ~path:(url path) ~policy:"fixture.read") in
  Http.route (Contract.bind declaration ~prepare) handler
let ingress ?(meth = "GET") ?(headers = []) ?(body = "") target =
  Ingress.make ~meth ~headers ~body ~target ~peer:(`Tcp (Eio.Net.Ipaddr.V4.loopback, 1))

let dispatch clock registry request =
  let result = ref None in
  let out = Output.create ~write:(fun ~claim wire -> claim (); result := Some wire) in
  let expires = Option.get (Mtime.add_span (Eio.Time.Mono.now clock) Mtime.Span.s) in
  Scope.with_request ~clock ~expires (fun scope -> Dispatch.dispatch_and_write registry scope request out);
  Option.get !result

let status n (wire : Reply.wire) = Alcotest.(check bool) "status" true
  (String.starts_with ~prefix:("HTTP/1.1 " ^ string_of_int n ^ " ") wire.head)

let registry () =
  let routes = List.init 256 (fun n ->
    let name = "r" ^ string_of_int n in Http.route (public name ("/" ^ name)) response) in
  let names xs = Http.routes (ok (Http.create xs)) |> List.map (fun (x : Http.manifest_entry) -> x.name) in
  Alcotest.(check (list string)) "discovery order" (List.sort String.compare (names routes)) (names (List.rev routes));
  let first = List.hd routes in
  let rec cyclic = first :: cyclic in
  List.iter (fun many -> assert (Http.create many = Error Http.Too_many_routes)) [first :: routes; cyclic];
  List.iter (fun pair -> assert (Http.create pair = Error Http.Duplicate_declaration))
    [[first; Http.route (public "other" "/r0") response]; [first; Http.route (public "r0" "/other") response]]

let routing clock =
  let registry = ok (Http.create [Http.route (public "hi" "/hi") response]) in
  let run ?meth path = dispatch clock registry (ingress ?meth path) in
  Alcotest.(check string) "query ignored" "ok" (run "/hi?query").body;
  status 404 (run "/absent");
  let head = run ~meth:"HEAD" "/hi" in status 405 head;
  Alcotest.(check string) "no implicit HEAD" "" head.body;
  List.iter (fun target -> status 400 (run target)) ["https://example.test/"; "//example/"; "/%2f"; "/a\\b"; "/a#b"; "/a b"];
  let head_route = protected ~meth:Head "hi.head" "/hi" (fun _ _ -> Ok ((), ())) response in
  let both = ok (Http.create [head_route; Http.route (public "hi" "/hi") response]) in
  let locate registry name = Option.map Framework_core.Safe_url.to_string (Http.url_for_get registry ~name) in
  Alcotest.(check (option string)) "GET from compiled name" (Some "/hi") (locate both "hi");
  Alcotest.(check (option string)) "HEAD is not a link" None (locate both "hi.head");
  let moved = ok (Http.create [Http.route (public "hi" "/new/location") response]) in
  Alcotest.(check (option string)) "relocated name" (Some "/new/location") (locate moved "hi");
  Alcotest.(check (option string)) "unknown name has no path fallback" None (locate moved "/hi");
  let guarded = ok (Http.create [protected "profile" "/me" (fun _ _ -> Error Contract.Forbidden) response]) in
  Alcotest.(check (option string)) "protected GET path" (Some "/me") (locate guarded "profile");
  status 403 (dispatch clock guarded (ingress "/me"));
  status 200 (dispatch clock both (ingress ~meth:"HEAD" "/hi"));
  let denied = dispatch clock both (ingress ~meth:"POST" "/hi") in
  status 405 denied;
  assert (List.mem "allow: GET, HEAD\r" (String.split_on_char '\n' denied.head))

let paged_routing clock =
  let endpoint default_per_page = Http.public_paged_get ~name:"reports" ~path:(url "/reports")
      ~reason:"public reports" ~default_per_page in
  List.iter (fun size -> assert (endpoint size = Error Http.Invalid_declaration)) [0;101];
  let calls = ref 0 in
  let handler () (input : Http.page_input) =
    incr calls; Http.text (Printf.sprintf "%d/%d" input.page input.per_page) in
  let reports = ok (endpoint 25) in
  let app = ok (Http.create [Http.route reports handler]) in
  let link ~page ~per_page = Http.page_link reports ~page ~per_page in
  List.iter (fun (page,per_page) -> assert (Result.is_error (link ~page ~per_page)))
    [0,1; 10_001,1; 1,0; 1,101];
  let target = Framework_core.Safe_url.to_string (ok (link ~page:10_000 ~per_page:100)) in
  let received = dispatch clock app (ingress target) in
  status 200 received;
  Alcotest.(check string) "maximum parameters round-trip" "10000/100" received.body;
  let run suffix = dispatch clock app (ingress ("/reports" ^ suffix)) in
  List.iter (fun (suffix, expected) ->
    let response = run suffix in status 200 response;
    Alcotest.(check string) "decoded page" expected response.body)
    ["","1/25"; "?page=2","2/25"; "?per_page=100","1/100";
     "?per_page=100&page=10000","10000/100"; "?page=1&per_page=1","1/1"];
  let admitted = !calls in
  List.iter (fun suffix ->
    let response = run suffix in status 422 response;
    Alcotest.(check string) "fixed rejection" "Invalid input" response.body)
    ["?"; "?page=0"; "?page=01"; "?page=10001"; "?per_page=0"; "?per_page=101";
     "?page=2&page=3"; "?per_page=2&per_page=2"; "?page="; "?page"; "?args=1"; "?PAGE=1";
     "?page=%32"; "?pag%65=1"; "?page=+2"; "?per_page=-2"; "?page=1&&per_page=2";
     "?page=1&"; "?&page=1"; "?page=1=2"; "?page=1;per_page=2"; "?page=" ^ String.make 1024 '1'];
  Alcotest.(check int) "invalid input never calls handler" admitted !calls

let browser_binding clock =
  let peer = `Tcp (Eio.Net.Ipaddr.V4.loopback, 19000) in
  let origin = Option.get (Ingress.loopback_origin peer) in
  let ingress target = Ingress.make_bound ~origin ~meth:"GET" ~headers:[] ~body:"" ~target ~peer in
  let declaration meth = ok (Declaration.protected_read ~meth ~name:"browser" ~path:(url "/browser")
    ~policy:"fixture.read") in
  let events = ref [] in
  let mark e = events := e :: !events in
  let with_frame s run = Reply.check_browser_entry s; mark "frame"; run () in
  let prepare s _ = Reply.check_browser_entry s; mark "prepare"; Error Contract.Forbidden in
  (match Contract.bind_browser (declaration Head) ~with_frame ~prepare with
   | exception Invalid_argument _ -> ()
   | _ -> Alcotest.fail "browser HEAD declaration accepted");
  let endpoint = Contract.bind_browser (declaration Get) ~with_frame ~prepare in
  let app = ok (Http.create [Http.route endpoint (fun () () -> mark "handler"; Http.text "unused")]) in
  let run target =
    let expires = Option.get (Mtime.add_span (Eio.Time.Mono.now clock) Mtime.Span.s) in
    Reply.with_listener_request ~origin ~clock ~expires @@ fun scope ->
    let reply = Scope.with_handler scope (fun () -> Contract.handle app scope (ingress target)) in
    Reply.wire (Reply.prepare scope ~head_only:false reply) in
  List.iter (fun target -> status 400 (run target)) ["/browser?"; "/browser?a=b"];
  Alcotest.(check (list string)) "no frame for noncanonical targets" [] !events;
  let expires = Option.get (Mtime.add_span (Eio.Time.Mono.now clock) Mtime.Span.s) in
  Reply.with_listener_request ~origin ~clock ~expires (fun scope ->
    let rejected = Scope.with_handler scope (fun () ->
      let rejected = Contract.handle app scope (ingress "/browser?") in
      ignore (Contract.handle app scope (ingress "/browser"));
      rejected) in
    let prepared = Reply.prepare scope ~head_only:false rejected in
    Reply.authorize scope prepared;
    let wire = Reply.wire prepared in
    status 400 wire;
    Alcotest.(check string) "fixed rejected query" "Invalid request target" wire.body);
  Alcotest.(check (list string)) "clean match spent the same entry once" ["frame"; "prepare"]
    (List.rev !events);
  events := [];
  status 403 (run "/browser");
  Alcotest.(check (list string)) "denied preparation skips handler" ["frame"; "prepare"] (List.rev !events)

let handling clock =
  let called = ref false in
  let run prepare handler = dispatch clock (ok (Http.create [protected "test" "/" prepare handler])) (ingress "/") in
  let handler n text = called := true; Http.text (string_of_int n ^ text) in
  status 403 (run (fun _ _ -> Error Contract.Forbidden) handler);
  status 422 (run (fun _ _ -> Error Invalid_input) handler);
  let failed = run (fun _ _ -> failwith "private prepare detail") handler in
  status 500 failed; assert (failed.body = "Internal server error" && not !called);
  let prepared _ _ = Ok (3, " units") in
  assert ((run prepared handler).body = "3 units" && !called);
  let failed = run prepared (fun _ _ -> failwith "private detail") in
  status 500 failed; assert (failed.body = "Internal server error");
  let cancelled = Eio.Cancel.Cancelled (Failure "fixture") in
  List.iter (fun error -> Alcotest.check_raises "propagates" error
    (fun () -> ignore (run prepared (fun _ _ -> raise error)))) [cancelled; Eio.Time.Timeout]

let cancelled_dispatch clock =
  List.iter (fun phase ->
    let reached, signal = Eio.Promise.create () and context, publish = Eio.Promise.create () in
    let park at = if phase = at then (Eio.Promise.resolve signal (); Eio.Fiber.await_cancel ()) in
    let endpoint = public "cancel" "/" in
    let registry = ok (Http.create [Http.route endpoint (fun () () -> park `Handler; Http.text "unused")]) in
    let output = Output.create ~write:(fun ~claim _ ->
      park `Open; claim (); park `Committed) in
    Eio.Fiber.both
      (fun () -> match Eio.Cancel.sub (fun cc ->
        Eio.Promise.resolve publish cc;
        let expires = Option.get (Mtime.add_span (Eio.Time.Mono.now clock) Mtime.Span.s) in
        Scope.with_request ~clock ~expires (fun scope ->
          Dispatch.dispatch_and_write registry scope (ingress "/") output)) with
        | exception Eio.Cancel.Cancelled _ -> ()
        | () -> Alcotest.fail "dispatch swallowed cancellation")
      (fun () -> let cc = Eio.Promise.await context in
        Eio.Promise.await reached; Eio.Cancel.cancel cc Exit);
    Alcotest.(check bool) "commit state after cancellation" (phase = `Committed) (Output.started output)
  ) [`Handler; `Open; `Committed]

let forms () =
  let headers = ["content-type", "application/x-www-form-urlencoded; charset=UTF-8"] in
  let decode body = Ingress.form (ingress ~headers ~body "/") in
  assert (decode "name=Ada+Lovelace&name=Eve&note=%3Ctest%3E" =
          Ok ["name","Ada Lovelace"; "name","Eve"; "note","<test>"]);
  let module V = Framework_core.Validation in
  let schema = V.map2 (fun email () -> email)
      (V.confirmed "email" (V.string ~max_length:80)) (V.accepted "terms") in
  let submit body = V.decode schema (Result.get_ok (decode body)) in
  assert (submit "terms=on&email=a%2Bb%40example.com&email_confirmation=a%2Bb@example.com"
          = Ok "a+b@example.com");
  List.iter (fun body -> assert (Result.is_error (submit body))) [
    "email=a&email_confirmation=a"; "terms=0&email=a&email_confirmation=a";
    "terms=1&email=a+b&email_confirmation=a%2Bb";
    "terms=1&email=a&email_confirmation=a&email%5Fconfirmation=a"];
  assert (Result.is_ok (decode (String.make 65536 'x')));
  assert (Result.is_ok (decode (String.concat "&" (List.init 64 (fun _ -> "x")))));
  List.iter (fun s -> assert (Result.is_error (decode s))) ["name=%"; "name=%GG"; String.make 65537 'x';
    String.concat "&" (List.init 65 (fun _ -> "x"))];
  assert (Result.is_error (Ingress.form (ingress ~body:"x=y" "/")))

let cursor_endpoint () =
  let module Wire = Framework_core.Cursor_token in
  let token = Result.get_ok (Wire.of_string "AQ") in
  let endpoint = Result.get_ok (Http.public_cursor_get ~name:"cursor" ~path:(url "/cursor") ~reason:"Page results") in
  assert (Framework_core.Safe_url.to_string (Http.cursor_link endpoint token) = "/cursor?cursor=AQ")

let () = cursor_endpoint (); Eio_main.run @@ fun env ->
  let clock = Eio.Stdenv.mono_clock env in
  Alcotest.run "http" ["router", List.map (fun (name, fn) -> Alcotest.test_case name `Quick fn)
    ["bounded deterministic registry", registry; "matcher", (fun () -> routing clock);
     "typed public page input", (fun () -> paged_routing clock);
     "clean browser binding", (fun () -> browser_binding clock);
     "guarded admission and failures", (fun () -> handling clock);
     "cancel during real dispatch and writing", (fun () ->
        Eio.Time.with_timeout_exn (Eio.Stdenv.clock env) 3. (fun () -> cancelled_dispatch clock)); "bounded private form", forms]]
