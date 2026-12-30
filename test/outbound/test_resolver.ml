module Rs = Framework_outbound_internal.Resolver

let one = String.make 4 '\001'
let ok_lookup ~host:_ ~port:_ = Ok [one]

(* The in-flight count is process-wide (spec S5), so every test starts and ends at zero.
   The cap is process-wide too (m-1): every resolver in this process uses [cap]. *)
let cap = 2
let check_idle what = Alcotest.(check int) what 0 (Rs.in_flight ())

let caps () =
  Eio_main.run @@ fun env ->
  let clock = Eio.Stdenv.mono_clock env in
  Eio.Switch.run @@ fun sw ->
  let gate, release = Eio.Promise.create () in
  let hung ~host:_ ~port:_ = Eio.Promise.await gate; Ok [one] in
  let resolver = Rs.create ~sw ~max_in_flight:cap hung in
  let timed_out () = match Rs.resolve resolver ~clock ~timeout_ms:20 ~host:"a.test" ~port:443 with
    | Rs.Timed_out -> () | _ -> Alcotest.fail "expected timeout" in
  timed_out (); timed_out ();
  (* Both timed-out lookups still hold their slots (S5). *)
  Alcotest.(check int) "slots held" 2 (Rs.in_flight ());
  (match Rs.resolve resolver ~clock ~timeout_ms:20 ~host:"a.test" ~port:443 with
   | Rs.Overloaded -> () | _ -> Alcotest.fail "expected Overloaded at the cap");
  Eio.Promise.resolve release ();
  Eio.Fiber.yield (); Eio.Fiber.yield ();
  check_idle "slots released";
  Alcotest.(check int) "one lookup per resolve" 2 (Rs.lookups resolver)

let answers () =
  Eio_main.run @@ fun env ->
  let clock = Eio.Stdenv.mono_clock env in
  Eio.Switch.run @@ fun sw ->
  let resolver = Rs.create ~sw ~max_in_flight:cap (fun ~host ~port:_ ->
    match host with
    | "fail.test" -> Error ()
    | "empty.test" -> Ok []
    | "raise.test" -> failwith "lookup raised"
    | _ -> Ok [one]) in
  (match Rs.resolve resolver ~clock ~timeout_ms:1000 ~host:"ok.test" ~port:443 with
   | Rs.Addresses [a] when a = one -> () | _ -> Alcotest.fail "addresses");
  List.iter (fun host ->
    match Rs.resolve resolver ~clock ~timeout_ms:1000 ~host ~port:443 with
    | Rs.Failed -> () | _ -> Alcotest.failf "%s: expected Failed" host)
    ["fail.test"; "empty.test"; "raise.test"];
  (* Guard: every finished lookup, including one that raised, released its slot. *)
  Eio.Fiber.yield ();
  check_idle "slot released";
  Alcotest.(check int) "lookups" 4 (Rs.lookups resolver)

(* S5 / I2: two resolvers (two clients) in one process share one in-flight count. *)
let process_wide () =
  Eio_main.run @@ fun env ->
  let clock = Eio.Stdenv.mono_clock env in
  let gate, release = Eio.Promise.create () in
  let hung ~host:_ ~port:_ = Eio.Promise.await gate; Ok [one] in
  Eio.Switch.run @@ fun sw1 ->
  Eio.Switch.run @@ fun sw2 ->
  let outcome r = Rs.resolve r ~clock ~timeout_ms:20 ~host:"a.test" ~port:443 in
  let timed_out r = match outcome r with Rs.Timed_out -> () | _ -> Alcotest.fail "expected timeout" in
  let first = Rs.create ~sw:sw1 ~max_in_flight:cap hung in
  timed_out first; timed_out first;
  (* Created after the first client filled the cap: creation must not reset the shared count. *)
  let second = Rs.create ~sw:sw2 ~max_in_flight:cap hung in
  let second_outcome = outcome second in
  Eio.Promise.resolve release ();
  Eio.Fiber.yield (); Eio.Fiber.yield ();
  (match second_outcome with
   | Rs.Overloaded -> () | _ -> Alcotest.fail "a second resolver must see the process-wide cap");
  check_idle "slots released";
  Alcotest.(check int) "second resolver did not look up" 0 (Rs.lookups second)

(* A guard so that a regression waits seconds, not the 60 s resolve timeout. *)
let bounded env f =
  match Eio.Time.with_timeout_exn (Eio.Stdenv.clock env) 2.0 f with
  | v -> v
  | exception Eio.Time.Timeout -> Alcotest.fail "resolve waited out its timeout instead of returning promptly"

(* A client switch that is cancelled but not finished: a protected child keeps it open. *)
let with_cancelled_switch ~sw:outer k =
  let hold, unhold = Eio.Promise.create () in
  let ready, set_ready = Eio.Promise.create () in
  Eio.Fiber.fork ~sw:outer (fun () ->
    try Eio.Switch.run (fun csw ->
      Eio.Fiber.fork ~sw:csw (fun () -> Eio.Cancel.protect (fun () -> Eio.Promise.await hold));
      Eio.Switch.fail csw Exit;
      Eio.Promise.resolve set_ready csw)
    with Exit -> ());
  let csw = Eio.Promise.await ready in
  Fun.protect ~finally:(fun () -> Eio.Promise.resolve unhold ()) (fun () -> k csw)

(* I1 (a): the client switch is cancelled before the lookup fiber can be forked. *)
let cancelled_client () =
  Eio_main.run @@ fun env ->
  let clock = Eio.Stdenv.mono_clock env in
  Eio.Switch.run @@ fun sw ->
  with_cancelled_switch ~sw (fun csw ->
    let r = Rs.create ~sw:csw ~max_in_flight:cap ok_lookup in
    (match bounded env (fun () -> Rs.resolve r ~clock ~timeout_ms:60_000 ~host:"a.test" ~port:443) with
     | exception Eio.Cancel.Cancelled _ -> ()
     | _ -> Alcotest.fail "expected the client switch's cancellation to propagate");
    check_idle "slot released";
    Alcotest.(check int) "no lookup ran" 0 (Rs.lookups r))

(* I1 (a): the caller runs inside the client switch when it is cancelled. *)
let cancelled_inside () =
  Eio_main.run @@ fun env ->
  let clock = Eio.Stdenv.mono_clock env in
  let raised = ref false in
  (try Eio.Switch.run (fun csw ->
     let r = Rs.create ~sw:csw ~max_in_flight:cap ok_lookup in
     Eio.Switch.fail csw Exit;
     match Rs.resolve r ~clock ~timeout_ms:60_000 ~host:"a.test" ~port:443 with
     | exception Eio.Cancel.Cancelled _ -> raised := true
     | _ -> ())
   with Exit -> ());
  Alcotest.(check bool) "cancellation propagated" true !raised;
  check_idle "slot released"

(* I1 (b): the client switch has finished. Eio's own Invalid_argument is re-raised after release. *)
let finished_client () =
  Eio_main.run @@ fun env ->
  let clock = Eio.Stdenv.mono_clock env in
  let csw = Eio.Switch.run (fun sw -> sw) in
  let r = Rs.create ~sw:csw ~max_in_flight:cap ok_lookup in
  (match Rs.resolve r ~clock ~timeout_ms:1000 ~host:"a.test" ~port:443 with
   | exception Invalid_argument _ -> ()
   | _ -> Alcotest.fail "expected Invalid_argument for a finished client switch");
  check_idle "slot released"

(* I1 (c): a call from another domain is refused by Eio and releases its slot. *)
let other_domain () =
  Eio_main.run @@ fun env ->
  let clock = Eio.Stdenv.mono_clock env in
  Eio.Switch.run @@ fun sw ->
  let r = Rs.create ~sw ~max_in_flight:cap ok_lookup in
  let refused = Eio.Domain_manager.run (Eio.Stdenv.domain_mgr env) (fun () ->
    match Rs.resolve r ~clock ~timeout_ms:1000 ~host:"a.test" ~port:443 with
    | exception Invalid_argument _ -> true
    | _ -> false) in
  Alcotest.(check bool) "refused" true refused;
  check_idle "slot released";
  (* The resolver is still usable from its own domain. *)
  (match Rs.resolve r ~clock ~timeout_ms:1000 ~host:"a.test" ~port:443 with
   | Rs.Addresses _ -> () | _ -> Alcotest.fail "same-domain resolve after refusal");
  check_idle "slot released again"

(* S5 guard: a lookup that started keeps its slot when the caller is cancelled. *)
let caller_cancelled_keeps_slot () =
  Eio_main.run @@ fun env ->
  let clock = Eio.Stdenv.mono_clock env in
  Eio.Switch.run @@ fun sw ->
  let gate, release = Eio.Promise.create () in
  let r = Rs.create ~sw ~max_in_flight:cap (fun ~host:_ ~port:_ -> Eio.Promise.await gate; Ok [one]) in
  (match Eio.Fiber.first
           (fun () -> ignore (Rs.resolve r ~clock ~timeout_ms:60_000 ~host:"a.test" ~port:443); `Resolved)
           (fun () -> `Caller_gone) with
   | `Caller_gone -> () | `Resolved -> Alcotest.fail "hung lookup resolved");
  Alcotest.(check int) "slot held after caller cancellation" 1 (Rs.in_flight ());
  Eio.Promise.resolve release ();
  Eio.Fiber.yield (); Eio.Fiber.yield ();
  check_idle "slot released when the lookup returns"

(* M4: a lookup that raises Cancelled while the client switch is live fails only that call. *)
let lookup_raises_cancelled () =
  Eio_main.run @@ fun env ->
  let clock = Eio.Stdenv.mono_clock env in
  let outcomes = ref [] in
  (match Eio.Switch.run (fun sw ->
     let r = Rs.create ~sw ~max_in_flight:cap (fun ~host ~port:_ ->
       if host = "cancel.test" then raise (Eio.Cancel.Cancelled Exit) else Ok [one]) in
     let go host = Rs.resolve r ~clock ~timeout_ms:1000 ~host ~port:443 in
     let a = go "cancel.test" in
     let b = go "ok.test" in
     outcomes := [a; b]) with
   | () -> ()
   | exception e -> Alcotest.failf "the client switch failed: %s" (Printexc.to_string e));
  (match !outcomes with
   | [Rs.Failed; Rs.Addresses _] -> ()
   | _ -> Alcotest.fail "expected Failed, then Addresses on the same client");
  check_idle "slot released"

(* M5: a non-positive timeout is a programming error. *)
let bad_timeout () =
  Eio_main.run @@ fun env ->
  let clock = Eio.Stdenv.mono_clock env in
  Eio.Switch.run @@ fun sw ->
  let r = Rs.create ~sw ~max_in_flight:cap ok_lookup in
  List.iter (fun timeout_ms ->
    match Rs.resolve r ~clock ~timeout_ms ~host:"a.test" ~port:443 with
    | exception Invalid_argument _ -> ()
    | _ -> Alcotest.failf "timeout_ms=%d must be refused" timeout_ms) [0; -5];
  check_idle "no slot taken";
  Alcotest.(check int) "no lookup" 0 (Rs.lookups r)

(* m-1: the cap is one number for the whole process. The first [create] fixes
   it; a later [create] with a different cap is a programming error. *)
let single_cap () =
  Eio_main.run @@ fun _env ->
  Eio.Switch.run @@ fun sw ->
  ignore (Rs.create ~sw ~max_in_flight:cap ok_lookup);
  List.iter (fun other ->
    match Rs.create ~sw ~max_in_flight:other ok_lookup with
    | exception Invalid_argument _ -> ()
    | _ -> Alcotest.failf "cap %d accepted after cap %d" other cap) [1; cap + 1; 256];
  (* Out-of-range caps are still refused, and the fixed cap still creates. *)
  List.iter (fun bad ->
    match Rs.create ~sw ~max_in_flight:bad ok_lookup with
    | exception Invalid_argument _ -> ()
    | _ -> Alcotest.failf "cap %d accepted" bad) [0; 257];
  ignore (Rs.create ~sw ~max_in_flight:cap ok_lookup)

(* m-3: the client switch is cancelled while a lookup is blocked. A caller
   under the client switch sees the cancellation promptly; the lookup keeps its
   slot until it returns (S5) and then releases it; and a Cancelled raised by
   the lookup on return is the client switch's own cancellation, so it
   propagates into the switch instead of finishing the lookup fiber normally. *)
let cancelled_while_blocked () =
  Eio_main.run @@ fun env ->
  let clock = Eio.Stdenv.mono_clock env in
  Eio.Switch.run @@ fun sw ->
  let gate, open_gate = Eio.Promise.create () in
  let blocked, set_blocked = Eio.Promise.create () in
  let caller_cancelled, set_caller_cancelled = Eio.Promise.create () in
  let lookup ~host:_ ~port:_ =
    (* Like getaddrinfo in a system thread: not interruptible. On return it
       notices that its context was cancelled. *)
    Eio.Cancel.protect (fun () -> Eio.Promise.resolve set_blocked (); Eio.Promise.await gate);
    Eio.Fiber.check ();
    Ok [one] in
  let client_outcome = ref `Running in
  let r = ref None in
  Eio.Fiber.fork ~sw (fun () ->
    (* The client switch is cancelled by its parent context (Fiber.first),
       not failed, so its outcome shows what the lookup fiber raised. *)
    Eio.Fiber.first
      (fun () ->
         (match Eio.Switch.run (fun csw ->
            let resolver = Rs.create ~sw:csw ~max_in_flight:cap lookup in
            r := Some resolver;
            match Rs.resolve resolver ~clock ~timeout_ms:60_000 ~host:"a.test" ~port:443 with
            | exception Eio.Cancel.Cancelled _ -> Eio.Promise.resolve set_caller_cancelled ()
            | _ -> Alcotest.fail "the caller must see the client switch's cancellation") with
          | () -> client_outcome := `Finished_cleanly
          | exception Eio.Cancel.Cancelled _ -> client_outcome := `Cancelled
          | exception e -> client_outcome := `Raised (Printexc.to_string e)))
      (fun () -> Eio.Promise.await blocked));
  bounded env (fun () -> Eio.Promise.await caller_cancelled);
  Alcotest.(check int) "slot held while the lookup is blocked" 1 (Rs.in_flight ());
  Eio.Promise.resolve open_gate ();
  for _ = 1 to 5 do Eio.Fiber.yield () done;
  check_idle "slot released when the lookup returns";
  (match !r with Some r -> Alcotest.(check int) "one lookup" 1 (Rs.lookups r) | None -> Alcotest.fail "resolver");
  match !client_outcome with
  | `Cancelled -> ()
  | `Finished_cleanly -> Alcotest.fail "the lookup fiber swallowed the client switch's cancellation"
  | `Running -> Alcotest.fail "the client switch did not finish"
  | `Raised e -> Alcotest.failf "the client switch raised %s" e

let () = Alcotest.run "outbound-resolver"
  [ "resolver", [ Alcotest.test_case "caps and hung slots (S5)" `Quick caps;
                  Alcotest.test_case "answers" `Quick answers;
                  Alcotest.test_case "process-wide cap (S5)" `Quick process_wide;
                  Alcotest.test_case "cancelled client switch" `Quick cancelled_client;
                  Alcotest.test_case "cancelled inside client switch" `Quick cancelled_inside;
                  Alcotest.test_case "finished client switch" `Quick finished_client;
                  Alcotest.test_case "other domain" `Quick other_domain;
                  Alcotest.test_case "caller cancelled keeps slot (S5)" `Quick caller_cancelled_keeps_slot;
                  Alcotest.test_case "lookup raises Cancelled" `Quick lookup_raises_cancelled;
                  Alcotest.test_case "non-positive timeout" `Quick bad_timeout;
                  Alcotest.test_case "single process cap (m-1)" `Quick single_cap;
                  Alcotest.test_case "cancelled while blocked (m-3)" `Quick cancelled_while_blocked ] ]
