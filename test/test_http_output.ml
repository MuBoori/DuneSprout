open Framework_http_internal
module Clock = Eio_mock.Clock.Mono
let expires = Mtime.of_uint64_ns 10L
let request clock f = Scope.with_request ~clock ~expires f
let writing clock f = request clock (fun a -> Scope.with_handler a ignore; f a)
let invalid label = Alcotest.check_raises label Scope.Invalid_scope
let started label = Alcotest.check_raises label Output.Already_started
let check = Alcotest.(check bool)
let send out scope p = Output.send out ~authorize:(fun () -> Reply.authorize scope p) (Reply.wire p)
let emergency out = Output.send out ~authorize:ignore (Reply.emergency ~head_only:true Timeout)

(* Exercise the Eio buffer's copy/flush/join lifetime. Both gates run with the
   buffer already open. No bytes enter it before the non-suspending claim. *)
let writer ?(flush_head = false) ?(before = ignore) ?(after = ignore) () =
  let bytes = Buffer.create 256 in
  let write ~claim (wire : Reply.wire) =
    Eio.Buf_write.with_flow (Eio.Flow.buffer_sink bytes) @@ fun buf ->
    before ();
    claim ();
    Eio.Buf_write.string buf wire.head;
    if flush_head then Eio.Buf_write.flush buf;
    after ();
    Eio.Buf_write.string buf wire.body;
    Eio.Buf_write.flush buf in
  Output.create ~write, bytes

let lines (wire : Reply.wire) =
  String.split_on_char '\n' wire.head |> List.map (fun line ->
    let line = String.trim line in
    match String.index_opt line ':' with
    | None -> line
    | Some index -> String.lowercase_ascii (String.sub line 0 index) ^
                    String.sub line index (String.length line - index))

let content clock =
  let module V = Framework_view.View in
  List.iter (fun n -> List.iter (fun make ->
    match make n with
    | exception Invalid_argument _ -> ()
    | _ -> Alcotest.fail "out-of-range status accepted")
    [(fun status -> Reply.text ~status "x"); (fun status -> Reply.html ~status (V.page ~title:"x" []))])
    [199; 600];
  writing clock @@ fun a ->
  let prepare ?(head_only = false) r = Reply.wire (Reply.prepare a ~head_only r) in
  let html = prepare (Reply.html (V.page ~title:"sample" [V.p [V.text "<unsafe>"]])) in
  let contains text fragment =
    let n = String.length fragment in
    let rec loop i = i + n <= String.length text &&
      (String.sub text i n = fragment || loop (i + 1)) in
    loop 0 in
  let target = Result.get_ok (Framework_core.Safe_url.of_string "/settings") in
  let redirect = Option.get (Reply.Redirect.to_local target) in
  let head = prepare ~head_only:true redirect in
  check "redirect HEAD preserves location" true (List.mem "location: /settings" (lines head));
  Alcotest.(check string) "redirect HEAD body" "" head.body;
  let denied = prepare (Reply.signed_response redirect) in
  check "signed handler refuses redirect" true (String.starts_with ~prefix:"HTTP/1.1 500" denied.head);
  check "signed denial has no Location" false (contains denied.head "location:");
  check "escaped document" true (contains html.body "&lt;unsafe&gt;");
  List.iter (fun header -> check header true (List.mem header (lines html)))
    ["content-type: text/html; charset=utf-8"; "x-content-type-options: nosniff";
     "referrer-policy: no-referrer"; "cache-control: no-store"; "x-frame-options: DENY";
     "content-security-policy: default-src 'none'; base-uri 'none'; frame-ancestors 'none'; form-action 'self'; style-src 'self'";
     "connection: close"];
  List.iter (fun (status, head_only, expected_body, length) ->
    let wire = prepare ~head_only (Reply.text ~status "abc") in
    check "numeric status" true (String.starts_with ~prefix:("HTTP/1.1 " ^ string_of_int status) wire.head);
    Alcotest.(check string) "payload" expected_body wire.body;
    Alcotest.(check (list string)) "length" length
      (List.filter (String.starts_with ~prefix:"content-length:") (lines wire)))
    [200, false, "abc", ["content-length: 3"]; 599, false, "abc", ["content-length: 3"];
     200, true, "", []; 204, false, "", []; 205, false, "", ["content-length: 0"];
     205, true, "", []; 304, false, "", []];
  let denied = prepare (Reply.method_not_allowed [Head; Get; Head]) in
  check "405" true (String.starts_with ~prefix:"HTTP/1.1 405 " denied.head);
  check "fixed sorted Allow" true (List.mem "allow: GET, HEAD" (lines denied))

let errors _clock =
  List.iter (fun (error, code) ->
    List.iter (fun head_only ->
      let wire = Reply.emergency ~head_only error in
      check "fixed status" true (String.starts_with ~prefix:("HTTP/1.1 " ^ code ^ " ") wire.head);
      check "complete head" true (String.ends_with ~suffix:"\r\n\r\n" wire.head);
      check "HEAD suppression" head_only (wire.body = "");
      check "emergency length" (not head_only)
        (List.exists (String.starts_with ~prefix:"content-length:") (lines wire))) [false; true])
    Reply.[Bad_request, "400"; Incomplete, "400"; Too_large, "413"; Expectation_failed, "417";
      Too_many_headers, "431"; Unsupported_version, "505"; Timeout, "408"; Internal_error, "500"]

let ownership clock =
  request clock @@ fun a ->
  let recipe, second_recipe = Scope.with_handler a (fun () ->
    let r = Reply.scope_response a (Reply.text "A") in
    invalid "cannot rebind under A" (fun () -> ignore (Reply.scope_response a r));
    r, Reply.scope_response a (Reply.text "unused")) in
  let p = Reply.prepare a ~head_only:false recipe in
  let plain = Reply.prepare a ~head_only:false (Reply.text "plain") in
  let second = Reply.prepare a ~head_only:false second_recipe in
  request clock (fun b ->
    Scope.with_handler b (fun () ->
      invalid "cannot rebind under B" (fun () -> ignore (Reply.scope_response b recipe)));
    invalid "B cannot prepare A" (fun () -> ignore (Reply.prepare b ~head_only:false recipe));
    let out, bytes = writer () in
    invalid "B cannot claim prepared plain reply from A" (fun () -> send out b plain);
    invalid "B cannot claim A" (fun () -> send out b p);
    Alcotest.(check int) "foreign recipe emitted no bytes" 0 (Buffer.length bytes);
    check "B still uncommitted" false (Output.started out);
    send out b (Reply.prepare b ~head_only:false (Reply.text "B"));
    check "B wrote its own response" true (String.ends_with ~suffix:"\r\n\r\nB" (Buffer.contents bytes)));
  let out, bytes = writer () in
  send out a p;
  check "A retained its grant" true (String.ends_with ~suffix:"\r\n\r\nA" (Buffer.contents bytes));
  let other, empty = writer () in
  invalid "bound grant spent on original connection" (fun () -> send other a p);
  invalid "all bound replies share one request grant" (fun () -> send other a second);
  Alcotest.(check int) "consumed emits nothing" 0 (Buffer.length empty)

let expiry clock =
  let opened, open_ = Eio.Promise.create () and resume, release = Eio.Promise.create () in
  let first = ref true in
  let before () = if !first then (
    first := false; Eio.Promise.resolve open_ (); Eio.Promise.await resume) in
  let out, bytes = writer ~before () in
  Eio.Fiber.both
    (fun () -> writing clock @@ fun a ->
      let prepared = Reply.prepare a ~head_only:false (Reply.text "original") in
      Alcotest.check_raises "deadline reached before claim" Eio.Time.Timeout (fun () -> send out a prepared))
    (fun () -> Eio.Promise.await opened; Clock.set_time clock expires; Eio.Promise.resolve release ());
  check "timeout leaves output unused" false (Output.started out);
  Alcotest.(check int) "no bytes on failed claim" 0 (Buffer.length bytes);
  emergency out;
  let sent = Buffer.contents bytes in
  check "fixed HEAD response only" true (String.starts_with ~prefix:"HTTP/1.1 408 " sent &&
    String.ends_with ~suffix:"\r\n\r\n" sent);
  started "only one fallback" (fun () -> emergency out);
  Alcotest.(check string) "no second status" sent (Buffer.contents bytes)

let competing_writers clock =
  let waiting, park = Eio.Promise.create () and resume, release = Eio.Promise.create () in
  let first = ref true in
  let before () = if !first then (
    first := false; Eio.Promise.resolve park (); Eio.Promise.await resume) in
  let out, bytes = writer ~before () in
  writing clock @@ fun a ->
  let recipe = Reply.prepare a ~head_only:false (Reply.text "first") in
  Eio.Fiber.both
    (fun () -> started "losing claim checked after sink opened" (fun () -> send out a recipe))
    (fun () -> Eio.Promise.await waiting; emergency out; Eio.Promise.resolve release ());
  Alcotest.(check string) "exactly one status" (Reply.emergency ~head_only:true Timeout).head
    (Buffer.contents bytes)

let claim_lifetime _clock =
  let saved = ref ignore in
  let out = Output.create ~write:(fun ~claim _ -> saved := claim; raise Exit) in
  Alcotest.check_raises "opening failed" Exit (fun () -> emergency out);
  started "claim expired with that write" (fun () -> !saved ());
  check "unused connection" false (Output.started out);
  let authorize () = raise Exit in
  let out = Output.create ~write:(fun ~claim _ ->
    Alcotest.check_raises "first authorization failed" Exit claim;
    started "claim is one-shot even on failure" claim) in
  Output.send out ~authorize (Reply.emergency ~head_only:true Timeout);
  check "failed authorization did not commit" false (Output.started out)

let post_claim failure clock =
  let claimed, announce = Eio.Promise.create () and resume, release = Eio.Promise.create () in
  let after () = Eio.Promise.resolve announce (); Eio.Promise.await resume;
    match failure with `Io -> raise (Eio.Net.err Eio.Net.Invalid_option) | `Cancel -> () in
  let out, bytes = writer ~after () in
  let cancelled, publish = Eio.Promise.create () in
  Eio.Fiber.both
    (fun () ->
      match Eio.Cancel.sub (fun cc -> Eio.Promise.resolve publish cc;
        writing clock (fun a -> send out a (Reply.prepare a ~head_only:false (Reply.text "done")))) with
      | exception Eio.Io _ when failure = `Io -> ()
      | exception Eio.Cancel.Cancelled _ when failure = `Cancel -> ()
      | () -> Alcotest.fail "post-claim failure did not propagate")
    (fun () ->
      let cc = Eio.Promise.await cancelled in
      Eio.Promise.await claimed;
      check "committed before suspension" true (Output.started out);
      started "competing fallback during write" (fun () -> emergency out);
      match failure with `Cancel -> Eio.Cancel.cancel cc Exit | `Io -> Eio.Promise.resolve release ());
  let original = Buffer.contents bytes in
  started "post-failure retry denied" (fun () -> emergency out);
  Alcotest.(check string) "no retry bytes" original (Buffer.contents bytes)

module F = Browser_writer_fixture
let browser clock f = Reply.with_browser_request ~profile:Protected ~clock ~expires f
let handling s f = Scope.with_handler s (fun () -> F.entry s f)
let stage s bridge renderer =
  Result.get_ok (Reply.stage_browser s (fun r -> Ok (bridge r renderer)))
let select ?(head_only = false) s t = Reply.prepare s ~head_only t
let status code (wire : Reply.wire) =
  check "status" true (String.starts_with ~prefix:("HTTP/1.1 " ^ string_of_int code ^ " ") wire.head)
let cookie_lines wire = List.filter (String.starts_with ~prefix:"set-cookie:") (lines wire)

let browser_denials clock =
  (* A foreign ticket forces a different outcome if preparation examines that
     recipe before the request's own recorded denial. *)
  browser clock @@ fun owner ->
  let renders = ref 0 and calls = ref 0 in
  let ticket = handling owner (fun () -> stage owner Reply.unchanged_cookies (fun () ->
    incr renders; Ok (F.read "classified-canary"))) in
  List.iter (fun (reason, code, message) ->
    List.iter (fun (head_only, alternate) ->
      browser clock @@ fun s ->
      let before = !calls in
      let response = handling s (fun () ->
        let denied = Reply.stage_browser s (fun _ -> incr calls; Error reason) in
        check "exact operation denial" true (denied = Error reason);
        invalid "denial cannot retry" (fun () ->
          ignore (Reply.stage_browser s (fun _ -> incr calls; Error Missing)));
        alternate) in
      let p = select ~head_only s response in
      let w = Reply.wire p in
      status code w;
      Alcotest.(check string) "fixed public denial" (if head_only then "" else message) w.body;
      check "no cookies" true (cookie_lines w = []);
      check "fixed referrer" true (List.mem "referrer-policy: no-referrer" (lines w));
      check "no storage" true (List.mem "cache-control: no-store" (lines w));
      invalid "denial cannot be reselected" (fun () -> ignore (select s alternate));
      let out, bytes = writer () in send out s p;
      Alcotest.(check string) "only approved bytes" (w.head ^ w.body) (Buffer.contents bytes);
      invalid "denial claim spent" (fun () -> Reply.authorize s p);
      Alcotest.(check int) "one attempted operation" (before + 1) !calls;
      Alcotest.(check int) "zero alternate renders" 0 !renders)
      [false, Reply.text "ordinary-canary"; false, ticket; true, ticket])
    Reply.[Denied, 403, "Forbidden"; Missing, 404, "Not found"; Conflict, 409, "Conflict";
           Invalid_input, 422, "Invalid input"; Unavailable, 503, "Service unavailable"];
  let owner_prepared = select owner ticket in
  status 200 (Reply.wire owner_prepared);
  Reply.authorize owner owner_prepared;
  Alcotest.(check int) "live foreign owner retained its renderer" 1 !renders

let browser_effects clock =
  let open Reply in
  List.iter (fun (bridge, output, code, count) ->
    browser clock @@ fun s ->
    let renders = ref 0 in
    let reply = handling s (fun () -> stage s bridge (fun () -> incr renders; Ok (output ()))) in
    let p = select s reply in
    let w = wire p in
    status code w;
    Alcotest.(check int) "selected cookie count" count (List.length (cookie_lines w));
    if code = 503 then Alcotest.(check string) "fixed delivery failure" "Service unavailable" w.body;
    authorize s p;
    Alcotest.(check int) "one render" 1 !renders)
    [F.issue, F.issued, 303, 2; F.clear, F.cleared, 303, 2;
     unchanged_cookies, (fun () -> F.form Validation_failed), 422, 0;
     unchanged_cookies, (fun () -> F.form Revision_conflict), 409, 0;
     unchanged_cookies, F.issued, 503, 0; F.issue, F.cleared, 503, 0;
     F.clear, (fun () -> F.read "projection-canary"), 503, 0;
     unchanged_cookies, (fun () -> F.read (String.make 65536 '&')), 503, 0];
  List.iter (fun head_only ->
    browser clock @@ fun s ->
    let renders = ref 0 in
    let reply = handling s (fun () ->
      let classified = stage s F.issue (fun () -> incr renders; Ok (F.issued ())) in
      if head_only then classified else text "plain selected") in
    let p = select ~head_only s reply in
    let w = wire p in
    status (if head_only then 503 else 200) w;
    Alcotest.(check string) "selected public body" (if head_only then "" else "plain selected") w.body;
    check "no cookies" true (cookie_lines w = []);
    authorize s p;
    Alcotest.(check int) "abandoned renderer never entered" 0 !renders) [true; false]

let browser_mismatch clock =
  let saved = ref None and renders = ref 0 in
  browser clock (fun a ->
    let ticket = handling a (fun () -> Result.get_ok (Reply.stage_browser a (fun r ->
      let plan = Reply.unchanged_cookies r (fun () -> incr renders; Ok (F.read "first")) in
      saved := Some plan; Ok plan))) in
    let pa = select a ticket in
    browser clock (fun b ->
      let response = handling b (fun () ->
        let result = Reply.stage_browser b (fun _ -> Ok (Option.get !saved)) in
        check "swapped plan failed to seal" true (result = Error Unavailable);
        Reply.text "other") in
      let pb = select b response in
      let out, bytes = writer () in
      invalid "foreign prepared selection" (fun () -> send out b pa);
      Alcotest.(check int) "before owner claim" 0 (Buffer.length bytes);
      status 503 (Reply.wire pb);
      send out b pb);
    Reply.authorize a pa);
  Alcotest.(check int) "swapped plan never rendered" 1 !renders;
  browser clock @@ fun s ->
  let reply = handling s (fun () ->
    let result = Reply.stage_browser s (fun _ -> raise Exit) in
    check "uncertain operation" true (result = Error Unavailable);
    Reply.text "ignore failure") in
  status 503 (Reply.wire (select s reply))

let browser_preparing clock =
  browser clock @@ fun s ->
  let waiting, announce = Eio.Promise.create () and resume, release = Eio.Promise.create () in
  let renders = ref 0 and exports = ref 0 and claims = ref 0 in
  let render () =
    Scope.check_writing s;
    incr renders;
    invalid "reentrant selection" (fun () -> ignore (select s (Reply.text "alternate")));
    Eio.Promise.resolve announce ();
    Eio.Promise.await resume;
    Scope.check_writing s;
    incr exports;
    Ok (F.issued ()) in
  let ticket = handling s (fun () -> stage s F.issue render) in
  let out, bytes = writer ~after:(fun () -> incr claims) () in
  Eio.Fiber.both
    (fun () ->
      let p = select s ticket in
      send out s p;
      let other, empty = writer () in
      invalid "duplicate classified claim" (fun () -> send other s p);
      Alcotest.(check int) "duplicate claim bytes" 0 (Buffer.length empty))
    (fun () ->
      Eio.Promise.await waiting;
      invalid "concurrent preparation" (fun () -> ignore (select s ticket));
      Alcotest.(check int) "nothing enqueued during render" 0 (Buffer.length bytes);
      Eio.Promise.resolve release ());
  List.iter (fun (label, count) -> Alcotest.(check int) label 1 !count)
    ["renderer", renders; "export", exports; "claim", claims];
  check "one issued response" true (String.starts_with ~prefix:"HTTP/1.1 303 " (Buffer.contents bytes))

let interrupted_delivery when_ how clock =
  let opened, announce = Eio.Promise.create () and resume, release = Eio.Promise.create () in
  let gate phase = if when_ = phase then (Eio.Promise.resolve announce (); Eio.Promise.await resume) in
  let after () = gate `Enqueued in
  let out, bytes = writer ~flush_head:(when_ = `Enqueued) ~before:(fun () -> gate `Sink) ~after () in
  let exports = ref 0 and claimed = ref false in
  let cc, publish = Eio.Promise.create () in
  Eio.Fiber.both
    (fun () ->
      try Eio.Cancel.sub (fun stop -> Eio.Promise.resolve publish stop;
        browser clock @@ fun s ->
        (if when_ = `Enqueued then (fun f -> f ()) else Eio.Cancel.protect) @@ fun () ->
        let export () = Scope.check_writing s; incr exports in
        let render () =
          gate `Before_export; export (); gate `After_export; export ();
          Ok (F.issued_form ()) in
        let ticket = handling s (fun () -> stage s F.issue render) in
        let p = select s ticket in
        send out s p;
        claimed := true)
      with Eio.Time.Timeout when how = `Expire -> ()
         | Eio.Cancel.Cancelled _ when how = `Cancel -> ())
    (fun () ->
      let stop = Eio.Promise.await cc in
      Eio.Promise.await opened;
      if when_ <> `Enqueued then (
        check "uncommitted" false (Output.started out);
        Alcotest.(check int) "zero bytes" 0 (Buffer.length bytes));
      (match how with `Expire -> Clock.set_time clock expires | `Cancel -> Eio.Cancel.cancel stop Exit);
      Eio.Promise.resolve release ());
  Alcotest.(check int) "live exports" (match when_ with
    | `Before_export -> 0 | `After_export -> 1 | `Sink | `Enqueued -> 2) !exports;
  if when_ = `Enqueued then (
    check "already committed" true (Output.started out);
    check "post-claim failure interrupted body" false !claimed;
    let prefix = Buffer.contents bytes in
    check "partial enqueue only" true (String.starts_with ~prefix:"HTTP/1.1 200 " prefix &&
      String.ends_with ~suffix:"\r\n\r\n" prefix);
    Alcotest.(check int) "one committed status" 1
      (List.length (List.filter (String.starts_with ~prefix:"HTTP/") (String.split_on_char '\n' prefix)));
    started "cannot send another status" (fun () -> emergency out))
  else (
    check "no completed write" false !claimed;
    check "no claim" false (Output.started out);
    Alcotest.(check int) "no partial export bytes" 0 (Buffer.length bytes))

let renderer_failures clock =
  List.iter (fun failing ->
    browser clock @@ fun s ->
    let exports = ref 0 in
    let ticket = handling s (fun () -> stage s F.issue (fun () ->
      Scope.check_writing s;
      incr exports;
      if failing then raise Exit else Error Delivery_unavailable)) in
    let p = select s ticket in
    let w = Reply.wire p in
    status 503 w;
    check "discarded partial export" true (cookie_lines w = [] && w.body = "Service unavailable");
    Reply.authorize s p;
    Alcotest.(check int) "one partial export" 1 !exports) [true; false];
  List.iter (fun ex ->
    browser clock @@ fun s ->
    let ticket = handling s (fun () -> stage s F.issue (fun () -> raise ex)) in
    Alcotest.check_raises "propagate fatal/timeout from renderer" ex (fun () -> ignore (select s ticket));
    invalid "failed renderer spent" (fun () -> ignore (select s ticket))) [Out_of_memory; Eio.Time.Timeout];
  browser clock @@ fun s ->
  let ready, announce = Eio.Promise.create () and resume, release = Eio.Promise.create () in
  let ticket = handling s (fun () -> stage s F.issue (fun () ->
    Eio.Promise.resolve announce ();
    Eio.Promise.await resume;
    Ok (F.issued ()))) in
  Eio.Fiber.both
    (fun () -> Alcotest.check_raises "writer rechecks after renderer returns" Eio.Time.Timeout
      (fun () -> ignore (select s ticket)))
    (fun () -> Eio.Promise.await ready; Clock.set_time clock expires; Eio.Promise.resolve release ())

let ticket_observers clock =
  let ticket s value = handling s (fun () ->
    stage s Reply.unchanged_cookies (fun () -> Ok (F.read value))) in
  let a = browser clock (fun owner ->
    let a = ticket owner "first-canary" in
    browser clock (fun other ->
      let b = ticket other "other-canary" in
      (* Both payloads are staged and live; the two witnesses and selectors
         have the same structural fields but different physical identities. *)
      check "opaque ticket equality" true (a = b);
      Alcotest.(check int) "opaque ticket compare" 0 (compare a b);
      Alcotest.(check int) "opaque ticket hash" (Hashtbl.hash a) (Hashtbl.hash b);
      let first = a, "first-canary" and other_value = b, "other-canary" in
      check "payload-bearing compare control" true (first <> other_value && compare first other_value <> 0);
      check "payload-bearing hash control" true (Hashtbl.hash first <> Hashtbl.hash other_value);
      let p = select other b in
      check "second staged value" true (String.ends_with ~suffix:"other-canary</p></body></html>" (Reply.wire p).body);
      Reply.authorize other p);
    let p = select owner a in
    check "first staged value" true (String.ends_with ~suffix:"first-canary</p></body></html>" (Reply.wire p).body);
    Reply.authorize owner p;
    a) in
  writing clock (fun plain ->
    invalid "classified ticket without slot" (fun () -> ignore (select plain a)));
  browser clock @@ fun s ->
  Scope.with_handler s ignore;
  let p = select s a in
  status 503 (Reply.wire p);
  Reply.authorize s p

let () = Alcotest.run "http output" ["wire", List.map (fun (name, test) ->
  Alcotest.test_case name `Quick (fun () -> Eio_main.run (fun env ->
    Eio.Time.with_timeout_exn (Eio.Stdenv.clock env) 3. (fun () -> test (Clock.make ()))))) [
  "renderer failure and post-resumption check", renderer_failures;
  "browser terminal selection", browser_denials; "closed effects and HEAD", browser_effects;
  "foreign plan and prepared identity", browser_mismatch; "one preparing writer", browser_preparing;
  "ticket observers and stale selection", ticket_observers;
  "cancel before export", interrupted_delivery `Before_export `Cancel;
  "expire after first export", interrupted_delivery `After_export `Expire;
  "cancel in open sink", interrupted_delivery `Sink `Cancel;
  "expire in open sink", interrupted_delivery `Sink `Expire;
  "cancel after enqueue", interrupted_delivery `Enqueued `Cancel;
  "status and representation", content; "fixed emergencies", errors; "owner-bound grants", ownership;
  "pre-claim expiry and fallback", expiry; "competing open writers", competing_writers;
  "claim lifetime", claim_lifetime; "post-claim IO failure", post_claim `Io;
  "post-claim cancellation", post_claim `Cancel]]
