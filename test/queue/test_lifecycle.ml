open Queue_lifecycle
module Time = Framework_db.Db_time
let ok = function Ok x -> x | Error _ -> Alcotest.fail "unexpected clock error"
let time n = ok (Time.of_epoch_ms n)
let start = ok (waiting ~floor:(time 0L) ~available:(time 10L))
let claimed now state = match ok (claim ~now:(time now) state) with
  | Claimed (state, generation) -> state, generation
  | _ -> Alcotest.fail "expected claim"
let changed generation action now state = match ok (act ~generation ~now:(time now) action state) with
  | Applied state -> state | _ -> Alcotest.fail "expected live ownership"

let lifecycle () =
  Alcotest.(check bool) "initial delay" true (ok (claim ~now:(time 9L) start) = Ineligible);
  let first, one = claimed 10L start in
  let extended = changed one Renew 20L first in
  let delayed = changed one Retry 30L extended in
  Alcotest.(check bool) "first retry delay" true (ok (claim ~now:(time 1029L) delayed) = Ineligible);
  let second, two = claimed 1030L delayed in
  Alcotest.(check bool) "earlier generation fenced" true (ok (act ~generation:one ~now:(time 1040L) Finish second) = Lost);
  let delayed = changed two Retry 1040L second in
  let third, three = claimed 6040L delayed in
  let final = changed three Retry 6050L third in
  Alcotest.(check bool) "exhausted" true (phase final = Terminal Exhausted);
  Alcotest.(check bool) "terminal never reclaimed" true (ok (claim ~now:(time 100000L) final) = Ineligible)

let expiry () =
  let first, one = claimed 10L start in
  Alcotest.(check bool) "backward clock" true (Result.is_error (act ~generation:one ~now:(time 9L) Renew first));
  let invalidated = match ok (act ~generation:one ~now:(time 30010L) Finish first) with
    | Expired state -> state | _ -> Alcotest.fail "expiry at equality must invalidate ownership" in
  let second, _ = claimed 30010L invalidated in
  let final, three = claimed 60010L second in
  Alcotest.(check bool) "third attempt" true (three = Third);
  Alcotest.(check bool) "successful settlement" true (phase (changed three Finish 60011L final) = Terminal Succeeded);
  match ok (claim ~now:(time 90010L) final) with
  | Spent state -> Alcotest.(check bool) "final lease expired" true (phase state = Terminal Exhausted)
  | _ -> Alcotest.fail "expected exhaustion"

let boundaries () =
  let at_limit = time 253402300799999L in
  let at_end = ok (waiting ~floor:at_limit ~available:at_limit) in
  Alcotest.(check bool) "lease deadline overflow" true (claim ~now:at_limit at_end = Error Invalid_time);
  let first, one = claimed 10L start in
  let observed = changed one Record_effect 999L first in
  Alcotest.(check int64) "effect advances floor" 999L (Time.to_epoch_ms (floor observed));
  Alcotest.(check int64) "effect keeps original expiry" 30010L (Time.to_epoch_ms (next observed));
  let renewed = changed one Renew 1000L first in
  Alcotest.(check int64) "renew from latest database time" 31000L (Time.to_epoch_ms (next renewed));
  let rejected = changed one Reject 30010L renewed in
  Alcotest.(check bool) "terminal retains attempt" true (attempt rejected = Some First && phase rejected = Terminal Rejected);
  Alcotest.(check bool) "terminal cannot be renewed" true (act ~generation:one ~now:at_limit Renew rejected = Ok Lost)

let storage () =
  let state, generation = claimed 10L start in
  let terminal = changed generation Finish 100L state in
  List.iter (fun lifecycle ->
    let stored = store lifecycle in
    Alcotest.(check bool) "round trip" true (restore stored = Ok lifecycle)
  ) [start; state; terminal];
  let stored = store terminal in
  Alcotest.(check int64) "seven day retention" 604800100L (Time.to_epoch_ms stored.next_ms);
  List.iter (fun row -> Alcotest.(check bool) "invalid storage shape" true (Result.is_error (restore row)))
    [{stored with active=true}; {stored with reason=2L}; {stored with attempts=0L};
     {stored with next_ms=time 101L}; {(store state) with attempts=0L}];
  let quarantined = ok (quarantine ~now:(time 1L) Invalid_payload start) in
  let row = store quarantined in
  Alcotest.(check bool) "unclaimed invalid payload" true
    (row.attempts = 0L && row.state_code = 4L && row.reason = 3L && restore row = Ok quarantined)

let chain_stages () =
  let stage = staged ~floor:(time 10L) in
  Alcotest.(check bool) "dormant has reserved inactive state" true
    (is_staged stage && not (store stage).active && restore (store stage) = Ok stage);
  Alcotest.(check bool) "dormant cannot be claimed even at the clock ceiling" true
    (ok (claim ~now:(time 253402300799999L) stage) = Ineligible);
  Alcotest.(check bool) "activation refuses backward clock" true
    (activate ~now:(time 9L) stage = Error Clock_regression);
  let ready = ok (activate ~now:(time 12L) stage) in
  Alcotest.(check bool) "activation enables one normal first claim" true
    (not (is_staged ready) && snd (claimed 12L ready) = First &&
     activate ~now:(time 12L) ready = Error Invalid_state);
  let stopped = ok (stop_staged ~now:(time 12L) stage) in
  Alcotest.(check bool) "stopped successor is terminal without claiming" true
    (phase stopped = Terminal Rejected && attempt stopped = None &&
     restore (store stopped) = Ok stopped && ok (claim ~now:(time 15L) stopped) = Ineligible);
  Alcotest.(check bool) "terminal cannot activate" true
    (activate ~now:(time 15L) stopped = Error Invalid_state)

let () = Alcotest.run "queue lifecycle" ["rules", [
  Alcotest.test_case "persisted state and retention" `Quick storage;
  Alcotest.test_case "clock limits and terminal attempt" `Quick boundaries;
  Alcotest.test_case "bounded retry schedule and fencing" `Quick lifecycle;
  Alcotest.test_case "lease expiry and terminality" `Quick expiry;
  Alcotest.test_case "ordered chain stages" `Quick chain_stages
]]
