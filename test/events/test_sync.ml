module B = Event_bootstrap
module P = Framework_events
let get = function Ok x -> x | Error _ -> Alcotest.fail "unexpected error"
let event ?(name="demo.report") ?(version=1) () =
  get (B.enum ~name ~version [1,"one"; 2,"two"] ~equal:Int.equal)
let listener event name slot order = get (B.listener event ~name ~version:1 ~slot ~order)
let checked expected = function Error e when e = expected -> () | _ -> Alcotest.fail "unexpected result"

let order () =
  let e = event () and earlier = event ~name:"before" () in
  let first = listener e "first" 5 2 and second = listener e "second" 1 4 in
  let other = listener earlier "observer" 0 0 in
  let calls = ref [] in
  let handle name value = calls := name :: !calls; if value = 1 then B.Accept else Refuse in
  let registry = get (B.registry [Event e; Event earlier] [Listener second; Listener other; Listener first]
      [B.bind other (handle "unused"); B.bind second (handle "second"); B.bind first (handle "first")]) in
  let descriptions = B.descriptions registry in
  assert (List.map (fun (d:B.description) -> d.name) descriptions = ["before"; "demo.report"]);
  let d = List.nth descriptions 1 in
  assert (d.version=1 && d.max_bytes=32 && d.codes=["one";"two"]);
  assert (List.map (fun (s:B.subscriber) -> s.name,s.slot,s.order) d.subscribers = ["first",5,2; "second",1,4]);
  let p = get (B.publisher registry e) in
  checked B.Foreign_declaration (B.publisher registry (event ()));
  checked P.Invalid_payload (P.publish p 3);
  assert (!calls=[]);
  let steps = get (P.publish p 1) in
  assert (List.map (fun (s:P.step) -> s.listener,s.version,s.disposition) steps =
          ["first",1,P.Accepted; "second",1,P.Accepted]);
  assert (List.rev !calls=["first";"second"]);
  let steps = get (P.publish p 2) in
  assert (List.map (fun (s:P.step) -> s.disposition) steps = [P.Refused]);
  assert (List.rev !calls=["first";"second";"first"])

let invalid () =
  let e = event () and foreign = event () in
  let a = listener e "a" 1 1 in
  let handler l = B.bind l (fun _ -> B.Accept) in
  let reg events subs binds = B.registry events subs binds in
  checked B.Duplicate (reg [Event e;Event foreign] [] []);
  checked B.Missing_binding (reg [Event e] [] []);
  checked B.Foreign_declaration (reg [Event foreign] [Listener a] [handler a]);
  checked B.Missing_binding (reg [Event e] [Listener a] []);
  checked B.Duplicate (reg [Event e] [Listener a] [handler a;handler a]);
  checked B.Foreign_declaration (reg [Event e] [] [handler a]);
  let same = listener e "a" 1 1 in
  checked B.Missing_binding (reg [Event e] [Listener a] [handler same]);
  List.iter (fun b -> checked B.Duplicate (reg [Event e] [Listener a;Listener b] [handler a;handler b]))
    [listener e "a" 2 2; listener e "b" 1 2; listener e "b" 2 1];
  List.iter (fun (slot,order) ->
    checked B.Invalid_declaration (B.listener e ~name:"a" ~version:1 ~slot ~order))
    [-1,0;8,0;0,65536;0,-1];
  let rec cyclic = B.Event e :: cyclic in
  checked B.Limit (reg cyclic [] []);
  let rec subs = B.Listener a :: subs and binds = handler a :: binds in
  checked B.Limit (reg [Event e] subs []);
  checked B.Limit (reg [Event e] [Listener a] binds)

let boundaries () =
  let e = event () in
  let a = listener e "a" 0 0 in
  let again = ref (fun () -> ()) in
  let reg = get (B.registry [Event e] [Listener a] [B.bind a (fun _ -> !again (); B.Accept)]) in
  let p = get (B.publisher reg e) and second = get (B.publisher reg e) in
  again := (fun () -> checked P.Busy (P.publish second 1));
  ignore (get (P.publish p 1));
  again := (fun () -> Domain.join (Domain.spawn (fun () -> checked P.Busy (P.publish second 1))));
  ignore (get (P.publish p 1));
  again := (fun () -> failwith "private exception details");
  let reports = get (P.publish p 1) in
  assert (List.map (fun (s:P.step) -> s.disposition) reports = [P.Failed]);
  again := (fun () -> raise (Eio.Cancel.Cancelled Exit));
  (match P.publish p 1 with exception Eio.Cancel.Cancelled Exit -> () | _ -> assert false);
  let backtrace = Printexc.get_callstack 0 in
  let wrap cause = Eio.Exn.Multiple [Exit,backtrace; Eio.Exn.Multiple [cause,backtrace],backtrace] in
  List.iter (fun cause ->
    let failure = wrap cause in
    again := (fun () -> raise failure);
    match P.publish p 1 with
    | exception reported when reported == failure -> ()
    | _ -> Alcotest.fail "nested shutdown exception was reduced to an ordinary disposition")
    [Eio.Cancel.Cancelled Exit; Out_of_memory; Stack_overflow; Sys.Break];
  again := (fun () -> raise (wrap Not_found));
  assert ((List.hd (get (P.publish p 1))).disposition=P.Failed);
  again := (fun () -> ());
  assert ((List.hd (get (P.publish p 1))).disposition=P.Accepted)

let codec_failures () =
  let faulty = ref false in
  let equal x y = if !faulty then failwith "private codec diagnostics" else x=y in
  let e = get (B.enum ~name:"sample" ~version:1 [1,"one";2,"two"] ~equal) in
  let l = listener e "probe" 0 0 in
  let registry = get (B.registry [Event e] [Listener l] [B.bind l (fun _ -> assert false)]) in
  let p = get (B.publisher registry e) in
  faulty := true;
  checked P.Invalid_payload (P.publish p 1);
  checked B.Invalid_declaration (B.enum ~name:"sample" ~version:1 [1,"one";2,"two"] ~equal);
  ignore (get (Event_testing.with_fake ~capacity:2 e (fun p -> checked P.Invalid_payload (P.publish p 1))))

let fake () =
  let e = event () in
  checked `Invalid_capacity (Event_testing.with_fake ~capacity:0 e (fun _ -> ()));
  let escaped, codes = get (Event_testing.with_fake ~capacity:2 e (fun outer ->
    checked P.Invalid_payload (P.publish outer 42);
    ignore (get (P.publish outer 2));
    let (), nested = get (Event_testing.with_fake ~capacity:1 e (fun inner ->
      ignore (get (P.publish inner 1)); checked P.Full (P.publish inner 1))) in
    assert (nested=["one"]);
    ignore (get (P.publish outer 1)); checked P.Full (P.publish outer 1); outer)) in
  assert (codes=["two";"one"]); checked P.Closed (P.publish escaped 1);
  let holder = ref None in
  (match Event_testing.with_fake ~capacity:1 e (fun p -> holder := Some p; raise Exit) with
   | exception Exit -> () | _ -> assert false);
  checked P.Closed (P.publish (Option.get !holder) 1)

let fake_isolation () =
  let e = event () in
  let child, outer_codes = get (Event_testing.with_fake ~capacity:1 e (fun outer ->
    let child = Domain.spawn (fun () -> get (Event_testing.with_fake ~capacity:1 e
      (fun inner -> P.publish inner 1))) in
    ignore (get (P.publish outer 2)); child)) in
  assert (Domain.join child = (Ok [], ["one"]) && outer_codes = ["two"]);
  (* An encoder already running outside the recorder lock cannot append
     after the scoped callback has returned. *)
  let arrived = Semaphore.Binary.make false and resume = Semaphore.Binary.make false in
  let encode_waits = Atomic.make false in
  let equal left right =
    if Atomic.exchange encode_waits false then (
      Semaphore.Binary.release arrived;
      Semaphore.Binary.acquire resume);
    left=right in
  let e = get (B.enum ~name:"race" ~version:1 [1,"one"] ~equal) in
  let child, recorded = get (Event_testing.with_fake ~capacity:1 e (fun p ->
    Atomic.set encode_waits true;
    let child = Domain.spawn (fun () -> P.publish p 1) in
    Semaphore.Binary.acquire arrived;
    child)) in
  Semaphore.Binary.release resume;
  checked P.Closed (Domain.join child);
  assert (recorded=[])

let fake_release () =
  let escaped, weak = ref None,Weak.create 1 in
  let record raises =
    let event = event () in
    Weak.set weak 0 (Some event);
    match Event_testing.with_fake ~capacity:1 event (fun publisher ->
      escaped := Some publisher;
      ignore (get (P.publish publisher 1));
      if raises then raise Exit) with
    | Ok _ when not raises -> ()
    | exception Exit when raises -> ()
    | _ -> assert false in
  List.iter (fun raises ->
    record raises;
    Gc.full_major ();
    assert (not (Weak.check weak 0));
    checked P.Closed (P.publish (Option.get !escaped) 1)) [false;true]

let () = Alcotest.run "synchronous events" ["registration", [
  Alcotest.test_case "ordered delivery, cutoff and metadata" `Quick order;
  Alcotest.test_case "duplicate, missing, foreign and oversized registrations" `Quick invalid;
  Alcotest.test_case "recursive, concurrent, exceptional and canceled dispatch" `Quick boundaries;
  Alcotest.test_case "reviewed codec error redaction" `Quick codec_failures;
  Alcotest.test_case "independent domains and scope close during encoding" `Quick fake_isolation;
  Alcotest.test_case "escaped fake releases its declaration" `Quick fake_release;
  Alcotest.test_case "bounded scoped recording" `Quick fake]]
