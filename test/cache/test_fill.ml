module C = Framework_cache
module Reader = Framework_cache_scoped
let get = Result.get_ok

let () = Eio_main.run @@ fun env ->
  let clock = Eio.Stdenv.mono_clock env in
  let cache = C.Memory.create (get (C.limits ~entries:1 ~bytes:256)) in
  let namespace = get (C.namespace "public") in
  let reader = C.Caller.attach ~clock (C.scope cache namespace) in
  let key = get (Reader.Key.text "title") in
  let ttl = get (Reader.ttl_ms 10_000L) and lease = get (Reader.ttl_ms 2000L) in
  let policy = get (Reader.policy ~lease ~wait_ms:1000L) in
  let calls = ref 0 in
  let loader () = incr calls; Eio.Time.Mono.sleep clock 0.04; Ok "once" in
  let values = Eio.Fiber.List.map
      (fun _ -> Reader.get_or_compute reader key ~ttl ~policy loader) [1;2;3;4;5;6] in
  assert (values = List.init 6 (fun _ -> Ok "once") && !calls = 1);
  assert (Reader.invalidate reader key = Ok true);
  assert (Reader.get_or_compute reader key ~ttl ~policy (fun () -> Error "load failed") =
          Error (Reader.Compute "load failed"));
  assert (Reader.get_or_compute reader key ~ttl ~policy (fun () -> Ok "second") = Ok "second");
  assert (Reader.invalidate reader key = Ok true);
  (match Reader.get_or_compute reader key ~ttl ~policy (fun () -> raise Exit) with
   | exception Exit -> () | _ -> assert false);
  assert (Reader.get_or_compute reader key ~ttl ~policy (fun () -> Ok "after error") = Ok "after error");
  assert (Reader.invalidate reader key = Ok true);
  let started,ready = Eio.Promise.create () in
  Eio.Fiber.first
    (fun () -> ignore (Reader.get_or_compute reader key ~ttl ~policy (fun () ->
      Eio.Promise.resolve ready (); Eio.Fiber.await_cancel ())))
    (fun () ->
      Eio.Promise.await started;
      let immediate = get (Reader.policy ~lease ~wait_ms:0L) in
      assert (Reader.get_or_compute reader key ~ttl ~policy:immediate (fun () -> assert false) = Error Reader.Wait_timeout));
  assert (Reader.get_or_compute reader key ~ttl ~policy (fun () -> Ok "after cancellation") = Ok "after cancellation")

let () = Eio_main.run @@ fun env ->
  let clock = Eio.Stdenv.mono_clock env in
  let cache = C.Memory.create (get (C.limits ~entries:2 ~bytes:256)) in
  let scope = C.scope cache (get (C.namespace "public")) in
  let reader = C.Caller.attach ~clock scope in
  let key = get (Reader.Key.text "manual") in
  let ttl = get (Reader.ttl_ms 5000L) in
  let policy = get (Reader.policy ~lease:ttl ~wait_ms:0L) in
  let computed () =
    assert (Reader.put reader key ~ttl "explicit" = Ok ());
    Ok "obsolete" in
  assert (Reader.get_or_compute reader key ~ttl ~policy computed = Ok "explicit");
  assert (Reader.get reader key = Ok (Some "explicit"))

let () = Eio_main.run @@ fun env ->
  let clock = Eio.Stdenv.mono_clock env in
  let store = C.Memory.create (get (C.limits ~entries:4 ~bytes:256)) in
  let scope = C.scope store (get (C.namespace "request")) in
  let key = get (Reader.Key.bool "enabled") and ttl = get (Reader.ttl_ms 1000L) in
  let read_after = C.Caller.with_caller ~clock scope (fun handle ->
    assert (Reader.put handle key ~ttl true = Ok ());
    Eio.Switch.run (fun sw ->
      Eio.Fiber.fork ~sw (fun () -> assert (Reader.get handle key = Error Reader.Unavailable)));
    let foreign = Domain.spawn (fun () -> Reader.get handle key) in
    assert (Domain.join foreign = Error Reader.Unavailable);
    assert (Reader.get handle key = Ok (Some true));
    handle) in
  assert (Reader.get read_after key = Error Reader.Unavailable);
  let escaped = ref None in
  (match C.Caller.with_caller ~clock scope (fun handle -> escaped := Some handle; raise Exit) with
   | exception Exit -> () | _ -> assert false);
  assert (Reader.get (Option.get !escaped) key = Error Reader.Unavailable);
  let started,ready = Eio.Promise.create () in
  Eio.Fiber.first
    (fun () ->
      C.Caller.with_caller ~clock scope (fun handle ->
        escaped := Some handle;
        Eio.Promise.resolve ready ();
        Eio.Fiber.await_cancel ()))
    (fun () -> Eio.Promise.await started);
  assert (Reader.get (Option.get !escaped) key = Error Reader.Unavailable)

let () = Eio_main.run @@ fun env ->
  let module C = Framework_cache in
  let get = Result.get_ok in
  let tag = get (C.Tag.make "entry") in
  let ttl = get (C.ttl_ms 60_000L) in
  let text = get (C.Key.text "note") and count = get (C.Key.counter "count") in
  let before_publish act key original expected =
    let store = C.Memory.create (get (C.limits ~entries:1 ~bytes:32)) in
    let scope = C.scope store (get (C.namespace "one")) in
    let caller = C.Caller.attach ~clock:(Eio.Stdenv.mono_clock env) scope in
    let policy = get (C.Caller.policy ~lease:ttl ~wait_ms:0L) in
    let compute () = act scope caller policy; Ok original in
    assert (C.Caller.get_or_compute ~tags:[tag] caller key ~ttl ~policy compute = expected) in
  before_publish (fun scope caller policy ->
    assert (C.put ~tags:[tag] scope text ~ttl (String.make 40 'x') = Error C.Capacity);
    assert (C.Caller.get_or_compute ~tags:[tag] caller text ~ttl ~policy (fun () ->
      failwith "oversize write retired the active fence") = Error C.Caller.Wait_timeout);
    assert (C.put ~tags:[tag] scope text ~ttl "put" = Ok ());
    assert (C.invalidate_tag scope tag = Ok 1))
    text "obsolete" (Error C.Caller.Lease_lost);
  before_publish (fun scope _ _ -> assert (C.add ~tags:[tag] scope text ~ttl "add" = Ok true))
    text "obsolete" (Ok "add");
  before_publish (fun scope _ _ -> assert (C.increment scope count ~initial:1L ~delta:2L ~ttl = Ok 3L))
    count 42L (Ok 3L)

let () = Eio_main.run @@ fun env ->
  let module C = Framework_cache in
  let get = Result.get_ok in
  let store = C.Memory.create (get (C.limits ~entries:2 ~bytes:32)) in
  let scope = C.scope store (get (C.namespace "one")) in
  let ttl = get (C.ttl_ms 60_000L) and short = get (C.ttl_ms 20L) in
  let tag = get (C.Tag.make "entry") in
  let key = get (C.Key.text "note") and other = get (C.Key.bool "other") in
  let caller = C.Caller.attach ~clock:(Eio.Stdenv.mono_clock env) scope in
  let policy = get (C.Caller.policy ~lease:short ~wait_ms:0L) in
  assert (C.put scope other ~ttl:short true = Ok ());
  let compute () =
    Eio.Time.sleep (Eio.Stdenv.clock env) 0.05;
    assert (C.put ~tags:[tag] scope key ~ttl "longpayload" = Ok ());
    assert (C.get scope other = Ok None);
    Ok "obsolete" in
  assert (C.Caller.get_or_compute ~tags:[tag] caller key ~ttl ~policy compute = Ok "longpayload")
