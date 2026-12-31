module S = Framework_http_internal.Scope
module Clock = Eio_mock.Clock.Mono
let expires = Mtime.of_uint64_ns 100L
let request clock f = S.with_request ~clock ~expires f
let invalid label = Alcotest.check_raises label S.Invalid_scope
let timed_out label = Alcotest.check_raises label Eio.Time.Timeout
let check_cancelled f =
  match f () with
  | exception Eio.Cancel.Cancelled _ -> ()
  | () -> Alcotest.fail "cancelled grant returned"

let identities _env clock =
  let witness, publish = Eio.Promise.create () and checked, resume = Eio.Promise.create () in
  Eio.Fiber.both
    (fun () ->
      request clock @@ fun a ->
      invalid "reading" (fun () -> S.check_handling a);
      S.with_handler a (fun () ->
        Eio.Promise.resolve publish a;
        Eio.Promise.await checked;
        S.check_handling a;
        invalid "nested handler" (fun () -> S.with_handler a ignore));
      S.check_writing a)
    (fun () ->
      let a = Eio.Promise.await witness in
      invalid "no binding" (fun () -> S.check_handling a);
      request clock (fun b ->
        S.with_handler b (fun () ->
          invalid "foreign live witness" (fun () -> S.check_handling a);
          S.check_handling b);
        S.check_writing b);
      Eio.Promise.resolve resume ())

let stale env clock =
  Eio.Switch.run @@ fun external_sw ->
  let done_, finish = Eio.Promise.create () in
  let witness = request clock (fun a ->
    S.with_handler a (fun () ->
      (* Observe any attempt to look up fiber state in the foreign domain. *)
      Eio.Domain_manager.run_raw (Eio.Stdenv.domain_mgr env) (fun () ->
        match S.check_handling a with
        | exception S.Invalid_scope -> ()
        | () -> Alcotest.fail "wrong domain admitted"
        | effect _, _ -> Alcotest.fail "fiber lookup before domain check");
      Eio.Fiber.fork ~sw:external_sw (fun () ->
        S.check_handling a;
        Eio.Promise.await done_;
        invalid "inherited binding after close" (fun () -> S.check_writing a)));
    a) in
  invalid "returned witness" (fun () -> S.check_writing witness);
  Eio.Promise.resolve finish ()

let expiry _env clock =
  request clock (fun a ->
    S.with_handler a (fun () -> Clock.set_time clock (Mtime.of_uint64_ns 99L); S.check_handling a);
    S.check_writing a;
    Clock.set_time clock expires;
    timed_out "equality in Writing" (fun () -> S.check_writing a));
  timed_out "expired before Reading" (fun () ->
    request clock (fun _ -> Alcotest.fail "entered an expired request"))

let handler_expiry _env clock =
  timed_out "expired handler cannot enter Writing" (fun () ->
    request clock (fun a -> S.with_handler a (fun () ->
      S.check_handling a;
      Clock.set_time clock expires;
      timed_out "equality in Handling" (fun () -> S.check_handling a))))

let current_fiber _env clock =
  request clock @@ fun a ->
  S.with_handler a (fun () ->
    Eio.Cancel.sub (fun local ->
      Eio.Cancel.cancel local Exit;
      check_cancelled (fun () -> S.check_handling a));
    S.check_handling a);
  S.check_writing a

let timeout_escape _env clock =
  Eio.Switch.run @@ fun external_sw ->
  let parked, park = Eio.Promise.create () and done_, finish = Eio.Promise.create () in
  let late = ref false in
  timed_out "caller-owned deadline race" (fun () ->
    Eio.Fiber.first
      (fun () -> request clock @@ fun a ->
        S.with_handler a (fun () ->
          Eio.Fiber.fork ~sw:external_sw (fun () ->
            Eio.Promise.await done_;
            invalid "timed-out inherited witness" (fun () -> S.check_handling a; late := true));
          Eio.Promise.resolve park ();
          Eio.Fiber.await_cancel ()))
      (fun () ->
        Eio.Promise.await parked;
        Clock.set_time clock expires;
        Eio.Time.Mono.sleep_until clock expires;
        raise Eio.Time.Timeout));
  Eio.Promise.resolve finish ();
  Eio.Fiber.yield ();
  Alcotest.(check bool) "no late effect" false !late

exception Handler_failed

let handler_origin _env clock =
  let cleanup = ref false in
  request clock @@ fun a ->
  Alcotest.check_raises "originating handler switch failed" Handler_failed (fun () ->
    S.with_handler a (fun () ->
      let trigger, fail = Eio.Promise.create () in
      S.fork_handler_daemon a (fun () -> Eio.Promise.await trigger; raise Handler_failed);
      Fun.protect (fun () -> Eio.Promise.resolve fail (); Eio.Fiber.await_cancel ())
        ~finally:(fun () -> Eio.Cancel.protect (fun () ->
          Eio.Fiber.check ();
          check_cancelled (fun () -> S.check_handling a);
          cleanup := true))));
  Eio.Fiber.check ();
  Alcotest.(check bool) "protected cleanup ran" true !cleanup;
  invalid "failed drain did not grant Writing" (fun () -> S.check_writing a)

let drain _env clock =
  let drained = ref false in
  request clock @@ fun a ->
  S.with_handler a (fun () ->
    let parked, park = Eio.Promise.create () in
    S.fork_handler_daemon a (fun () ->
      Fun.protect (fun () -> Eio.Promise.resolve park (); Eio.Fiber.await_cancel ())
        ~finally:(fun () -> Eio.Cancel.protect (fun () ->
          invalid "handling revoked before join" (fun () -> S.check_handling a);
          invalid "writing waits for join" (fun () -> S.check_writing a);
          Eio.Fiber.yield ();
          drained := true)));
    Eio.Promise.await parked);
  Alcotest.(check bool) "daemon joined" true !drained;
  S.check_writing a;
  invalid "no new handler after drain" (fun () -> S.with_handler a ignore)

let cancellation stage _env clock =
  let late = ref 0 and observed = ref false in
  Eio.Cancel.sub @@ fun parent ->
  let stop check =
    Eio.Cancel.cancel parent Exit;
    Eio.Fiber.check (); (* protected current context remains live *)
    check_cancelled (fun () -> check (); incr late);
    observed := true in
  let run () = request clock @@ fun a ->
    Eio.Cancel.protect @@ fun () ->
    S.with_handler a (fun () ->
      (match stage with
       | `Preparation -> stop (fun () -> S.check_handling a)
       | `Handler -> S.check_handling a; Eio.Fiber.yield (); stop (fun () -> S.check_handling a)
       | `Writing -> ()));
    S.check_writing a;
    if stage = `Writing then stop (fun () -> S.check_writing a) in
  (try run () with Eio.Cancel.Cancelled _ -> ());
  Alcotest.(check bool) "cancellation check exercised" true !observed;
  Alcotest.(check int) "no effects after cancellation" 0 !late

let stopped_runtime () =
  let witness = Eio_main.run (fun _ -> request (Clock.make ()) Fun.id) in
  invalid "owner domain outside the request runtime" (fun () -> S.check_writing witness)

module R = Framework_http_internal.Reply
module F = Browser_writer_fixture

module C = Framework_http_internal.Contract
module D = Framework_http_internal.Declaration
module I = Framework_http_internal.Ingress
let peer = `Tcp (Eio.Net.Ipaddr.V4.loopback, 1)
let origin = Option.get (I.loopback_origin peer)
let browser clock f = R.with_listener_request ~origin ~clock ~expires f

let matched ~with_frame ~prepare handler =
  let path = Result.get_ok (Framework_core.Safe_url.of_string "/fixture") in
  let declaration = Result.get_ok (D.protected_read ~meth:Get ~name:"fixture" ~path ~policy:"fixture") in
  let registry = Result.get_ok (C.create [C.route (C.bind_browser declaration ~with_frame ~prepare) handler]) in
  let ingress = I.make_bound ~origin ~meth:"GET" ~target:"/fixture" ~headers:[] ~body:"" ~peer in
  fun scope -> C.handle registry scope ingress

let matched_once ~in_child env clock =
  let opened, publish = Eio.Promise.create () and tried, finish = Eio.Promise.create () in
  let closed, close = Eio.Promise.create () and inspected, confirm = Eio.Promise.create () in
  let saved = ref None and rematch = ref None and events = ref [] in
  let mark name = events := name :: !events in
  let repeat_match () = ignore ((Option.get !rematch) ()) in
  Eio.Switch.run @@ fun sw ->
  browser clock @@ fun scope ->
  let with_frame s run =
    let first = !saved = None in
    mark "frame";
    F.Frame.with_frame Issue s (fun () ->
      if not first then R.text "duplicate frame" else (
        saved := Some run;
        repeat_match ();
        Eio.Promise.resolve publish run;
        Eio.Promise.await tried;
        Eio.Domain_manager.run_raw (Eio.Stdenv.domain_mgr env) (fun () ->
          match run () with
          | exception S.Invalid_scope -> ()
          | _ -> Alcotest.fail "foreign continuation admitted"
          | effect _, _ -> Alcotest.fail "fiber lookup before domain validation");
        let result, deliver = Eio.Promise.create () in
        Eio.Fiber.fork ~sw (fun () ->
          ignore (F.Frame.snapshot s);
          if in_child then Eio.Promise.resolve deliver (run ());
          Eio.Promise.await closed;
          invalid "inherited frame after close" (fun () -> ignore (F.Frame.snapshot s));
          invalid "inherited continuation after close" (fun () -> ignore (run ()));
          Eio.Promise.resolve confirm ());
        let result = if in_child then Eio.Promise.await result else run () in
        invalid "second call after return" (fun () -> ignore (run ()));
        repeat_match ();
        result)) in
  let prepare s _ =
    let first = not (List.mem "prepare" !events) in
    mark "prepare";
    if first then (
      repeat_match ();
      invalid "reentrant continuation during preparation" (fun () -> ignore ((Option.get !saved) ())));
    let snapshot = F.Frame.snapshot s in
    mark "charge";
    Ok ((), snapshot) in
  let handler () (snapshot : F.Frame.scenario) =
    mark "handler";
    Result.get_ok (R.stage_browser scope (fun reservation ->
      mark "operation";
      let document = match snapshot with Issue -> F.read "snapshot" | _ -> failwith "wrong frame" in
      Ok (R.unchanged_cookies reservation (fun () ->
        S.check_writing scope;
        invalid "frame unavailable to writer" (fun () -> ignore (F.Frame.snapshot scope));
        mark "render"; Ok document)))) in
  let handle = matched ~with_frame ~prepare handler in
  rematch := Some (fun () -> handle scope);
  let reply = S.with_handler scope (fun () ->
    Eio.Fiber.fork ~sw (fun () ->
      let run = Eio.Promise.await opened in
      invalid "sibling cannot take first call" (fun () -> ignore (run ()));
      invalid "sibling cannot resolve frame" (fun () -> ignore (F.Frame.snapshot scope));
      Eio.Promise.resolve finish ());
    let reply = handle scope in
    mark "close";
    Eio.Promise.resolve close ();
    Eio.Promise.await inspected;
    repeat_match ();
    reply) in
  let prepared = R.prepare scope ~head_only:false reply in
  R.authorize scope prepared;
  Alcotest.(check bool) "owner rendered" true (String.starts_with ~prefix:"HTTP/1.1 200 " (R.wire prepared).head);
  Alcotest.(check (list string)) "one admitted sequence"
    ["frame"; "prepare"; "charge"; "handler"; "operation"; "close"; "render"] (List.rev !events)

let matched_exit _env clock =
  List.iter (fun exit ->
    let saved = ref None and prepared = ref 0 in
    let checked, confirm = Eio.Promise.create () and closed, close = Eio.Promise.create () in
    Eio.Switch.run @@ fun sw ->
    browser clock @@ fun scope ->
    let dropped, drop = Eio.Promise.create () and cleared, clear = Eio.Promise.create () in
    let with_frame s run =
      let frame_body () =
        saved := Some run;
        Eio.Fiber.fork ~sw (fun () ->
          ignore (F.Frame.snapshot s);
          Eio.Promise.await dropped;
          R.check_browser_entry s;
          invalid "input cleared before entry closure" (fun () -> ignore (F.Frame.snapshot s));
          Eio.Promise.resolve clear ();
          Eio.Promise.await closed;
          invalid "unused inherited continuation revoked" (fun () -> ignore (run ()));
          Eio.Promise.resolve confirm ());
        match exit with
        | `Skip -> R.text "unselected"
        | `Raise -> raise Exit
        | `Cancel -> Eio.Cancel.sub (fun cc -> Eio.Cancel.cancel cc Exit; Eio.Fiber.check (); run ()) in
      Fun.protect (fun () -> F.Frame.with_frame Missing s frame_body) ~finally:(fun () ->
        Eio.Promise.resolve drop (); Eio.Promise.await cleared) in
    let handle = matched ~with_frame ~prepare:(fun _ _ -> incr prepared; Ok ((), ()))
        (fun () () -> R.text "unexpected") in
    let reply = S.with_handler scope (fun () ->
      let reply = match exit with
        | `Cancel -> check_cancelled (fun () -> ignore (handle scope)); R.text "cancelled"
        | `Skip | `Raise -> handle scope in
      S.check_handling scope;
      invalid "unused saved continuation revoked before draining" (fun () -> ignore ((Option.get !saved) ()));
      Eio.Promise.resolve close (); Eio.Promise.await checked;
      reply) in
    let wire = R.wire (R.prepare scope ~head_only:false reply) in
    Alcotest.(check string) "controlled exit" (match exit with `Skip -> "unselected"
      | `Raise -> "Internal server error" | `Cancel -> "cancelled") wire.body;
    Alcotest.(check int) "zero preparations" 0 !prepared
  ) [`Skip; `Raise; `Cancel]

let parked_preparation _env clock =
  Eio.Switch.run @@ fun sw ->
  let parked, park = Eio.Promise.create () and resumed, resume = Eio.Promise.create () in
  let checked, confirm = Eio.Promise.create () and handlers = ref 0 in
  let with_frame s run = F.Frame.with_frame Issue s (fun () ->
    Eio.Fiber.fork ~sw (fun () ->
      invalid "preparation returned after frame closure" (fun () -> ignore (run ()));
      Eio.Promise.resolve confirm ());
    Eio.Promise.await parked;
    R.text "frame returned") in
  let prepare _ _ = Eio.Promise.resolve park (); Eio.Promise.await resumed; Ok ((), ()) in
  let handle = matched ~with_frame ~prepare (fun () () -> incr handlers; R.text "unexpected") in
  browser clock @@ fun s ->
  S.with_handler s (fun () ->
    ignore (handle s);
    Eio.Promise.resolve resume (); Eio.Promise.await checked);
  Alcotest.(check int) "closed preparation never reached handler" 0 !handlers

let browser_entries env clock =
  let effects = ref 0 and continuations = ref 0 in
  browser clock @@ fun a ->
  let stage () = R.stage_browser a (fun r ->
    incr effects; Ok (R.unchanged_cookies r (fun () -> Ok (F.read "rightful")))) in
  let resume () = R.check_browser_entry a; incr continuations in
  let ticket = S.with_handler a (fun () ->
    let active, announce = Eio.Promise.create () and checked, finish = Eio.Promise.create () in
    let closed, close = Eio.Promise.create () and revoked, confirm = Eio.Promise.create () in
    Eio.Switch.run @@ fun sw ->
    Eio.Fiber.fork ~sw (fun () ->
      Eio.Promise.await active;
      invalid "pre-entry sibling continuation" resume;
      invalid "pre-entry sibling reservation" (fun () -> ignore (stage ()));
      Eio.Promise.resolve finish ());
    let ticket = F.entry a (fun () ->
      Eio.Promise.resolve announce ();
      Eio.Promise.await checked;
      Eio.Domain_manager.run_raw (Eio.Stdenv.domain_mgr env) (fun () ->
        match stage () with
        | exception S.Invalid_scope -> ()
        | _ -> Alcotest.fail "foreign domain admitted"
        | effect _, _ -> Alcotest.fail "looked up fiber before domain validation");
      browser clock (fun b -> S.with_handler b (fun () ->
        F.entry b (fun () ->
          invalid "live foreign continuation" resume;
          invalid "live foreign stage" (fun () -> ignore (stage ()));
          R.text "nested") |> ignore));
      let result, publish = Eio.Promise.create () in
      Eio.Fiber.fork ~sw (fun () ->
        resume ();
        Eio.Promise.resolve publish (Result.get_ok (stage ()));
        Eio.Promise.await closed;
        invalid "revoked inherited continuation" resume;
        invalid "revoked inherited stage" (fun () -> ignore (stage ()));
        Eio.Promise.resolve confirm ());
      let result = Eio.Promise.await result in
      invalid "cannot rebind classified ticket" (fun () -> ignore (R.scope_response a result));
      result) in
    Eio.Promise.resolve close ();
    Eio.Promise.await revoked;
    invalid "spent entry" (fun () -> ignore (F.entry a (fun () -> incr effects; ticket)));
    ticket) in
  let p = R.prepare a ~head_only:false ticket in
  R.authorize a p;
  Alcotest.(check bool) "owner rendered" true (String.starts_with ~prefix:"HTTP/1.1 200 " (R.wire p).head);
  Alcotest.(check int) "one callback" 1 !effects;
  Alcotest.(check int) "one continuation" 1 !continuations

let browser_reservation _env clock =
  browser clock @@ fun a ->
  let calls = ref 0 in
  let response = S.with_handler a (fun () -> F.entry a (fun () ->
    let reserved, announce = Eio.Promise.create () and tried, finish = Eio.Promise.create () in
    Eio.Switch.run @@ fun sw ->
    Eio.Fiber.fork ~sw (fun () ->
      Eio.Promise.await reserved;
      invalid "concurrent reservation" (fun () ->
        ignore (R.stage_browser a (fun _ -> incr calls; Error Missing)));
      Eio.Promise.resolve finish ());
    Result.get_ok (R.stage_browser a (fun r ->
      incr calls;
      Eio.Promise.resolve announce ();
      Eio.Promise.await tried;
      invalid "reentrant reservation" (fun () ->
        ignore (R.stage_browser a (fun _ -> incr calls; Error Missing)));
      Ok (R.unchanged_cookies r (fun () -> Ok (F.read "owner"))))))) in
  let p = R.prepare a ~head_only:false response in
  R.authorize a p;
  Alcotest.(check int) "one operation" 1 !calls

let outstanding_stage _env clock =
  let entered, announce = Eio.Promise.create () and resume, release = Eio.Promise.create () in
  let renders = ref 0 in
  Eio.Switch.run @@ fun sw ->
  browser clock @@ fun s ->
  let reply = S.with_handler s (fun () -> F.entry s (fun () ->
    Eio.Fiber.fork ~sw (fun () ->
      invalid "operation resumed outside entry" (fun () ->
        ignore (R.stage_browser s (fun r ->
          let plan = R.unchanged_cookies r (fun () -> incr renders; Ok (F.read "parked")) in
          Eio.Promise.resolve announce ();
          Eio.Promise.await resume;
          Ok plan))));
    Eio.Promise.await entered;
    R.text "ignored pending operation")) in
  let prepared = R.prepare s ~head_only:false reply in
  Alcotest.(check bool) "unresolved attempt unavailable" true
    (String.starts_with ~prefix:"HTTP/1.1 503 " (R.wire prepared).head);
  Eio.Promise.resolve release ();
  Eio.Fiber.yield ();
  R.authorize s prepared;
  Alcotest.(check int) "no pending render" 0 !renders

let interrupted_operation _env clock =
  browser clock @@ fun s ->
  let response = S.with_handler s (fun () -> F.entry s (fun () ->
    let saved = ref None in
    timed_out "operation timeout propagates" (fun () ->
      ignore (R.stage_browser s (fun attempt -> saved := Some attempt; raise Eio.Time.Timeout)));
    invalid "interrupted reservation has released its grant" (fun () ->
      ignore (R.unchanged_cookies (Option.get !saved) (fun () -> Ok (F.read "unreachable"))));
    R.text "fallback")) in
  let p = R.prepare s ~head_only:false response in
  Alcotest.(check bool) "uncertain failure stays terminal" true
    (String.starts_with ~prefix:"HTTP/1.1 503 " (R.wire p).head);
  R.authorize s p

let browser_writing_domain env clock =
  browser clock @@ fun s ->
  let reply = S.with_handler s (fun () -> F.entry s (fun () ->
    Result.get_ok (R.stage_browser s (fun r ->
      Ok (R.unchanged_cookies r (fun () -> Ok (F.read "domain owner"))))))) in
  let foreign f = Eio.Domain_manager.run_raw (Eio.Stdenv.domain_mgr env) (fun () ->
    match f () with
    | exception S.Invalid_scope -> ()
    | () -> Alcotest.fail "foreign writing admitted"
    | effect _, _ -> Alcotest.fail "fiber lookup before domain validation") in
  foreign (fun () -> ignore (R.prepare s ~head_only:false reply));
  let p = R.prepare s ~head_only:false reply in
  foreign (fun () -> R.authorize s p);
  R.authorize s p

let () = Alcotest.run "http scope" ["ownership",
  Alcotest.test_case "stopped runtime" `Quick stopped_runtime :: List.map (fun (name, test) ->
  Alcotest.test_case name `Quick (fun () -> Eio_main.run (fun env ->
    Eio.Time.with_timeout_exn (Eio.Stdenv.clock env) 3. (fun () -> test env (Clock.make ()))))) [
  "matched owner continuation", matched_once ~in_child:false;
  "matched inherited continuation", matched_once ~in_child:true; "matched frame exits", matched_exit;
  "parked matched preparation", parked_preparation;
  "interrupted operation", interrupted_operation; "abandoned operation", outstanding_stage; "foreign writer domain", browser_writing_domain;
  "browser dynamic entry", browser_entries; "browser reservation", browser_reservation;
  "concurrent identities", identities; "inherited and wrong-domain witnesses", stale;
  "absolute expiry", expiry; "handler expiry", handler_expiry; "cancelled current fiber", current_fiber; "post-timeout cleanup", timeout_escape;
  "failed handler switch", handler_origin; "normal daemon drain", drain;
  "cancelled preparation", cancellation `Preparation; "cancelled handler", cancellation `Handler;
  "cancelled writing", cancellation `Writing]]
