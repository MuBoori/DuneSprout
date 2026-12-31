open Framework_http_internal
module C = Browser_fixture_contract
module R = Browser_fixture_root
module Clock = Eio_mock.Clock.Mono
module Token = Framework_crypto.Token

let require condition message = if not condition then failwith message
let expires = Mtime.of_uint64_ns 10L
let peer = `Tcp (Eio.Net.Ipaddr.V4.loopback, 19000)
let origin = Option.get (Ingress.loopback_origin peer)
let ingress () = Ingress.make_bound ~origin ~meth:"GET" ~target:"/probe" ~headers:[] ~body:"" ~peer
let app route = Result.get_ok (Contract.create [route])
let route runtime = R.route runtime ~name:"probe" ~path:"/probe"
let run ?(protect = false) clock app write =
  Reply.with_listener_request ~origin ~clock ~expires @@ fun scope ->
  let dispatch () = Dispatch.dispatch_and_write app scope (ingress ()) (Output.create ~write) in
  if protect then Eio.Cancel.protect dispatch else dispatch ()

let capture clock app =
  let emitted = ref [] in
  run clock app (fun ~claim wire -> claim (); emitted := wire :: !emitted);
  match !emitted with [wire] -> wire | _ -> failwith "expected one selected response"

let check_status code head =
  require (String.starts_with ~prefix:("HTTP/1.1 " ^ string_of_int code ^ " ") head) "status"
let status code (wire : Reply.wire) = check_status code wire.head

let fields name head = String.split_on_char '\n' head
  |> List.filter_map (fun line -> match String.index_opt line ':' with
    | Some colon when String.lowercase_ascii (String.sub line 0 colon) = name ->
        Some (String.sub line (colon + 1) (String.length line - colon - 1))
    | _ -> None)

let issued_value attrs name field =
  let prefix = " " ^ name ^ "=" in
  require (String.length field = String.length prefix + 43 + String.length attrs
    && String.starts_with ~prefix field && String.ends_with ~suffix:attrs field)
    "invalid protected cookie value";
  String.sub field (String.length prefix) 43

let occurrences value wire =
  let size = String.length value in
  let rec count start total =
    match String.index_from_opt wire start value.[0] with
    | Some pos when pos <= String.length wire - size ->
        let total = if String.sub wire pos size = value then total + 1 else total in
        count (pos + 1) total
    | _ -> total in
  count 0 0

let issued_fields profile ~head ~body =
  let session_name, csrf_name, attrs = match profile with
    | Browser_origin.Protected -> "__Host-fw-session", "__Host-fw-csrf", "; Secure; HttpOnly; Path=/; SameSite=Lax\r"
    | Loopback -> "fw-dev-session", "fw-dev-csrf", "; HttpOnly; Path=/; SameSite=Lax\r" in
  check_status 303 head;
  require (fields "location" head = [" /detail\r"]) "incorrect protected redirect target";
  require (body = "") "nonempty protected redirect body";
  match fields "set-cookie" head with
  | [session; csrf] ->
      let session = issued_value attrs session_name session in
      let csrf = issued_value attrs csrf_name csrf in
      let wire = head ^ body in
      require (occurrences session wire = 1 && occurrences csrf wire = 1)
        "unexpected protected credential occurrence";
      session, csrf
  | _ -> failwith "expected two separate protected cookies"

let no_cookies head = require (fields "set-cookie" head = []) "unexpected protected cookie"

let response_controls () =
  let session = String.make 43 'A' and csrf = String.make 43 'E' in
  let attrs = "; Secure; HttpOnly; Path=/; SameSite=Lax\r\n" in
  let session_field = " __Host-fw-session=" ^ session ^ attrs in
  let csrf_field = "set-cookie: __Host-fw-csrf=" ^ csrf ^ attrs in
  let redirect ?(location = "/detail") ?(session = "set-cookie:" ^ session_field)
      ?(extra = "") ?(body = "") () =
    ("HTTP/1.1 303 See Other\r\nlocation: " ^ location ^ "\r\n" ^
      session ^ csrf_field ^ extra ^ "\r\n", body) in
  let denial ?(extra = "") () = "HTTP/1.1 409 Conflict\r\n" ^ extra ^ "\r\n", "Conflict" in
  let observe (head, body) = ignore (issued_fields Protected ~head ~body) in
  let deny (head, _) = no_cookies head in
  observe (redirect ());
  observe (redirect ~session:("SeT-CoOkIe:" ^ session_field) ());
  deny (denial ());
  let cookie_count = "expected two separate protected cookies"
  and denial_cookie = "unexpected protected cookie"
  and location = "incorrect protected redirect target" in
  let cases = [
    cookie_count, observe, redirect ~extra:"set-cookie: invalid\r\n" ();
    cookie_count, observe,
      redirect ~extra:("SeT-CoOkIe: __Host-fw-session=" ^ session ^ attrs) ();
    "invalid protected cookie value", observe,
      redirect ~session:("set-cookie: __Host-fw-session=" ^ session ^ "; Path=/\r\n") ();
    denial_cookie, deny, denial ~extra:"set-cookie: invalid\r\n" ();
    denial_cookie, deny,
      denial ~extra:"SeT-CoOkIe: __Host-fw-session=; Secure; HttpOnly; Path=/; SameSite=Lax; Max-Age=0\r\n" ();
    location, observe, redirect ~location:"/ready" ();
    location, observe, redirect ~extra:"Location: /detail\r\n" ();
    "unexpected protected credential occurrence", observe, redirect ~extra:("x-control: " ^ session ^ "\r\n") ();
    "nonempty protected redirect body", observe, redirect ~body:csrf ();
  ] in
  List.iter (fun (expected, check, wire) -> match check wire with
    | () -> failwith ("Protected observer accepted: " ^ expected)
    | exception Failure message -> require (message = expected) "wrong protected oracle failure") cases

let matches runtime purpose token value =
  let parsed = Result.get_ok (Token.parse runtime purpose value) in
  let digest = Result.get_ok (Token.digest runtime token) in
  require (Result.get_ok (Token.matches runtime parsed digest)) "issued cookie disagrees with candidate"

let real runtime =
  let seen = ref None and attempts = ref 0 in
  let app = app (route runtime ~on_attempt:(fun () -> incr attempts)
    ~on_candidates:(fun s c -> seen := Some (s,c)) R.issue_redirect) in
  let wire = capture (Clock.make ()) app in
  let s, c = issued_fields Loopback ~head:wire.head ~body:wire.body in
  require (!attempts = 1) "one confirmed operation";
  match !seen with
  | Some (session,csrf) ->
      matches runtime C.Session.value session s;
      matches runtime C.Csrf.value csrf c
  | None -> failwith "expected candidate pair"

(* Real tokens through the protected writer, without forging an HTTPS listener
   or supplying any ingress to this render-only scope. *)
let protected_writer runtime =
  let clock = Clock.make () and attempts = ref 0 in
  let predecessor = Result.get_ok (Token.create runtime C.Session.value) in
  let session = Result.get_ok (Token.create runtime C.Session.value) in
  let csrf = Result.get_ok (Token.create runtime C.Csrf.value) in
  Reply.with_browser_request ~profile:Protected ~clock ~expires @@ fun scope ->
  let ticket = Scope.with_handler scope (fun () ->
    Reply.with_browser_entry scope @@ fun () ->
    C.with_frame scope R.issue_redirect ~predecessor ~delivery:(R.delivery runtime scope)
      ~outcome:Confirmed ~on_attempt:(fun () -> incr attempts) @@ fun () ->
    Result.get_ok (C.stage scope (fun attempt ->
      Result.map (Browser_fixture_bridge.issue_plan attempt) (C.issue scope attempt session csrf)))) in
  let prepared = Reply.prepare scope ~head_only:false ticket in
  Reply.authorize scope prepared;
  let wire = Reply.wire prepared in
  let s, c = issued_fields Protected ~head:wire.head ~body:wire.body in
  require (!attempts = 1) "one protected issue";
  matches runtime C.Session.value session s;
  matches runtime C.Csrf.value csrf c

(* Park a real provider's successful result before the scoped caller receives it.
   The mock clock changes only at that barrier, during Handling. *)
let handling_expiry runtime =
  let clean_form = match R.issue_form with
    | C.Issue (Form document) -> C.Clean_form (Ready, document)
    | _ -> failwith "expected the fixed login template" in
  let check (label, action, expire_after, expected) =
    let clock = Clock.make () and events = ref [] and mints = ref 0 in
    let parked, announce = Eio.Promise.create () and resumed, resume = Eio.Promise.create () in
    let record event = events := event :: !events in
    let mint event purpose () =
      let result = Token.create runtime purpose in
      require (Result.is_ok result) "real Handling mint failed";
      record event;
      incr mints;
      if !mints = expire_after then (Eio.Promise.resolve announce (); Eio.Promise.await resumed);
      result in
    let delivery scope =
      record "delivery";
      let actual = R.delivery runtime scope in
      {C.session_cookie_value = (fun t -> record "session-export"; actual.session_cookie_value t);
       csrf_value = (fun t -> record "csrf-export"; actual.csrf_value t)} in
    let registry = app (route runtime ~mint_session:(mint "session" C.Session.value)
      ~mint_csrf:(mint "csrf" C.Csrf.value) ~delivery ~on_attempt:(fun () -> record "attempt")
      ~on_candidates:(fun _ _ -> record "candidates") action) in
    Eio.Fiber.both (fun () ->
      match run clock registry (fun ~claim _ -> record "write"; claim ()) with
      | exception Eio.Time.Timeout -> ()
      | () -> failwith "Handling mint expiry swallowed")
      (fun () -> Eio.Promise.await parked; Clock.set_time clock expires; Eio.Promise.resolve resume ());
    let observed = List.rev !events in
    if observed = expected then None
    else Some (Printf.sprintf "%s expected [%s], observed [%s]" label
      (String.concat ", " expected) (String.concat ", " observed)) in
  let failures = List.filter_map check [
    "predecessor", R.issue_form, 1, ["session"];
    "first candidate", R.issue_form, 2, ["session"; "delivery"; "session"];
    "second candidate", R.issue_form, 3, ["session"; "delivery"; "session"; "csrf"];
    "clean form", clean_form, 2, ["session"; "delivery"; "csrf"];
  ] in
  if failures <> [] then failwith (String.concat " / " failures)

let controlled runtime fault =
  let clock = Clock.make () and first = ref 0 and second = ref 0 and attempts = ref 0 in
  let stop, publish_stop = Eio.Promise.create () and parked, announce = Eio.Promise.create ()
  and resumed, resume = Eio.Promise.create () in
  let delivery scope =
    let real = R.delivery runtime scope in
    let session_cookie_value s =
      incr first;
      match fault with
      | `First -> Error Framework_crypto.Error.Provider_unavailable
      | _ ->
          let result = real.C.session_cookie_value s in
          require (Result.is_ok result) "real first export failed";
          (match fault with `Cancel | `Expire ->
            Eio.Promise.resolve announce (); Eio.Promise.await resumed | _ -> ());
          result in
    let csrf_value c =
      incr second;
      match fault with `Second -> Error Framework_crypto.Error.Provider_unavailable
      | _ -> real.csrf_value c in
    {C.session_cookie_value; csrf_value} in
  let app = app (route runtime ~delivery ~on_attempt:(fun () -> incr attempts) R.issue_form) in
  let writes = ref 0 in
  let execute () = run ~protect:true clock app (fun ~claim wire -> claim (); incr writes;
    status 503 wire;
    let public = Reply.with_browser_request ~profile:Protected ~clock ~expires (fun s ->
      Scope.with_handler s ignore;
      Reply.wire (Reply.prepare s ~head_only:false (Reply.text ~status:503 "Service unavailable"))) in
    require (wire.head = public.head && wire.body = public.body) "classified bytes in fixed failure") in
  (match fault with
   | `First | `Second -> execute ()
   | `Cancel | `Expire ->
      Eio.Fiber.both (fun () ->
        match Eio.Cancel.sub (fun cc -> Eio.Promise.resolve publish_stop cc;
          execute ()) with
        | exception Eio.Time.Timeout when fault = `Expire -> ()
        | exception Eio.Cancel.Cancelled _ when fault = `Cancel -> ()
        | () -> failwith "interruption swallowed")
        (fun () -> let cc = Eio.Promise.await stop in Eio.Promise.await parked;
          require (!writes = 0) "issued before second export";
          (if fault = `Cancel then Eio.Cancel.cancel cc Exit else Clock.set_time clock expires);
          Eio.Promise.resolve resume ()));
  require (!attempts = 1 && !first = 1 && !second = (if fault = `Second then 1 else 0))
    "wrong attempt or export count";
  require (!writes = (match fault with `Cancel | `Expire -> 0 | _ -> 1)) "wrong claim count"


let invalid fn =
  match fn () with exception Scope.Invalid_scope -> () | _ -> failwith "foreign evidence accepted"

let evidence runtime =
  let clock = Clock.make () in
  let session () = Result.get_ok (Token.create runtime C.Session.value) in
  let predecessor = session () and candidate = session () in
  let csrf = Result.get_ok (Token.create runtime C.Csrf.value) in
  let effects = ref 0 in
  let with_frame scope action predecessor =
    C.with_frame scope action ~predecessor ~delivery:(R.delivery runtime scope)
      ~outcome:Confirmed ~on_attempt:(fun () -> incr effects) in
  let request f = Reply.with_browser_request ~profile:Protected ~clock ~expires f in
  let handling scope f = Scope.with_handler scope (fun () -> Reply.with_browser_entry scope f) in
  let stale =
    let saved = ref None in
    request (fun s -> ignore (handling s (fun () -> with_frame s R.clear predecessor (fun () ->
      ignore (C.stage s (fun attempt -> saved := Some attempt; Error Reply.Unavailable));
      Reply.text "finished"))));
    Option.get !saved in
  request (fun owner ->
    let ticket = handling owner (fun () -> with_frame owner R.issue_form predecessor (fun () ->
      Result.get_ok (C.stage owner (fun attempt ->
        invalid (fun () -> C.clear owner attempt);
        invalid (fun () -> C.issue owner stale candidate csrf);
        require (!effects = 0) "wrong action or stale reservation counted";
        let receipt = Result.get_ok (C.issue owner attempt candidate csrf) in
        invalid (fun () -> C.issue owner attempt candidate csrf);
        let probe action predecessor =
          ignore (with_frame owner action predecessor (fun () ->
            invalid (fun () -> Browser_fixture_bridge.issue_plan attempt receipt);
            Reply.text "probe")) in
        (* A newly bound frame has no authority over the committed receipt,
           even with identical action and predecessor handles. *)
        probe R.issue_form predecessor;
        probe R.issue_redirect predecessor;
        probe R.issue_form candidate;
        request (fun other ->
          let foreign_ticket = handling other (fun () -> with_frame other R.clear predecessor (fun () ->
            Result.get_ok (C.stage other (fun foreign ->
              invalid (fun () -> Browser_fixture_bridge.issue_plan foreign receipt);
              invalid (fun () -> C.clear other attempt);
              require (!effects = 1) "foreign reservation counted";
              let cleared = Result.get_ok (C.clear other foreign) in
              invalid (fun () -> Browser_fixture_bridge.clear_plan attempt cleared);
              Ok (Browser_fixture_bridge.clear_plan foreign cleared))))) in
          let selected = Reply.prepare other ~head_only:false foreign_ticket in
          Reply.authorize other selected; status 303 (Reply.wire selected));
        Ok (Browser_fixture_bridge.issue_plan attempt receipt))))) in
    let selected = Reply.prepare owner ~head_only:false ticket in
    Reply.authorize owner selected; status 200 (Reply.wire selected);
    require (!effects = 2) "lawful owner issue and nested clear counts")

let resumed_service runtime =
  let clock = Clock.make () and attempts = ref 0 in
  let entered, signal = Eio.Promise.create () and release, resume = Eio.Promise.create ()
  and finished, finish = Eio.Promise.create () in
  let predecessor = Result.get_ok (Token.create runtime C.Session.value) in
  Reply.with_browser_request ~profile:Protected ~clock ~expires @@ fun scope ->
  let selected = Scope.with_handler scope (fun () -> Reply.with_browser_entry scope (fun () ->
    let on_attempt () = incr attempts; Eio.Promise.resolve signal (); Eio.Promise.await release in
    C.with_frame scope R.clear ~predecessor ~delivery:(R.delivery runtime scope) ~outcome:Confirmed
      ~on_attempt (fun () -> Eio.Switch.run (fun sw ->
        let denied = C.stage scope (fun attempt ->
          Eio.Fiber.fork ~sw (fun () ->
            invalid (fun () -> C.clear scope attempt);
            Eio.Promise.resolve finish ());
          Eio.Promise.await entered;
          Error Reply.Unavailable) in
        require (denied = Error Reply.Unavailable) "unavailable operation";
        (* Same live frame. Only the terminated operation has lost its reservation. *)
        Eio.Promise.resolve resume ();
        Eio.Promise.await finished;
        Reply.text "public selector")))) in
  let prepared = Reply.prepare scope ~head_only:false selected in
  Reply.authorize scope prepared; status 503 (Reply.wire prepared);
  require (!attempts = 1) "suspended attempt replayed"

let outcomes runtime =
  List.iter (fun action -> List.iter (fun (outcome, code) ->
    let attempts = ref 0 and exports = ref 0 in
    let delivery _ =
      let unexpected _ = incr exports; Error Framework_crypto.Error.Provider_unavailable in
      {C.session_cookie_value = unexpected; csrf_value = unexpected} in
    let wire = capture (Clock.make ()) (app (route runtime ~outcome ~choice:Public ~delivery
      ~on_attempt:(fun () -> incr attempts) action)) in
    status code wire;
    no_cookies wire.head;
    require (!attempts = 1 && !exports = 0
      && wire.body = (if code = 503 then "Service unavailable" else "Conflict")) "denied operation")
    [C.Unknown, 503; C.Rolled_back, 409]) [R.issue_form; R.clear]

let ticket_observers runtime =
  let observe = Browser_fixture_controller.observe in
  let clock = Clock.make () in
  let request f = Reply.with_listener_request ~origin ~clock ~expires f in
  let stage scope projection = Scope.with_handler scope (fun () ->
    Contract.handle (app (route runtime (R.read projection))) scope (ingress ())) in
  let view scope ticket code suffix =
    let prepared = Reply.prepare scope ~head_only:false ticket in
    Reply.authorize scope prepared;
    let wire = Reply.wire prepared in status code wire;
    require (String.ends_with ~suffix wire.body) "wrong projection" in
  let stale = request (fun a ->
    let first = stage a "projection-A" in
    request (fun b ->
      let second = stage b "projection-B" in
      require (observe first second = (true, 0, true)) "ordinary ticket observers changed";
      let x = first, "projection-A" and y = second, "projection-B" in
      let equal, order, same_hash = observe x y in
      require (not equal && order <> 0 && not same_hash) "ordinary payload-bearing observer control";
      view b second 200 "projection-B</p></body></html>");
    request (fun b ->
      ignore (stage b "projection-C");
      view b first 503 "Service unavailable");
    Eio.Fiber.yield ();
    view a first 200 "projection-A</p></body></html>";
    first) in
  request (fun b -> Scope.with_handler b ignore; view b stale 503 "Service unavailable");
  print_endline "ordinary observer: real inert tickets equal, compare=0, hashes equal; payload control differs in all three"

let () = Eio_main.run @@ fun env ->
  Eio.Time.with_timeout_exn (Eio.Stdenv.clock env) 10. @@ fun () ->
  response_controls ();
  Result.get_ok (R.with_runtime ~domain_mgr:(Eio.Stdenv.domain_mgr env) (fun runtime ->
    real runtime;
    protected_writer runtime;
    handling_expiry runtime;
    evidence runtime;
    resumed_service runtime;
    outcomes runtime;
    ticket_observers runtime;
    List.iter (controlled runtime) [`First; `Second; `Cancel; `Expire];
    Ok ()))
