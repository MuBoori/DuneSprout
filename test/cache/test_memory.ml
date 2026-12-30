module C = Framework_cache
let get = Result.get_ok
let scope store name = C.scope store (get (C.namespace name))
let () =
  let store = C.Memory.create (get (C.limits ~entries:4 ~bytes:100)) in
  let left = scope store "left" and right = scope store "right" in
  let ttl = get (C.ttl_ms 10_000L) in
  let label = get (C.Key.text ~max_bytes:20 "label") in
  let total = get (C.Key.counter "total") in
  assert (C.get left label = Ok None);
  assert (C.add left label ~ttl "hello" = Ok true);
  assert (C.add left label ~ttl "again" = Ok false);
  assert (C.get right label = Ok None);
  assert (C.put left label ~ttl "\000" = Error C.Invalid_input);
  assert (C.touch left label ~ttl = Ok true);
  assert (C.invalidate left label = Ok true);
  assert (C.invalidate left label = Ok false);
  let start = Atomic.make false in
  let worker () =
    while not (Atomic.get start) do Domain.cpu_relax () done;
    for _ = 1 to 500 do
      ignore (get (C.increment left total ~initial:0L ~delta:1L ~ttl))
    done in
  let domains = Array.init 4 (fun _ -> Domain.spawn worker) in
  Atomic.set start true;
  Array.iter Domain.join domains;
  assert (C.get left total = Ok (Some 2000L));
  assert (C.increment left total ~initial:0L ~delta:Int64.max_int ~ttl = Error C.Overflow);
  assert (C.get left total = Ok (Some 2000L));
  let lock = get (C.lock_key "refresh") and short = get (C.ttl_ms 10L) in
  let first = Option.get (get (C.acquire left lock ~ttl:short)) in
  assert (C.release right first = Error C.Invalid_input);
  Unix.sleepf 0.025;
  let current = Option.get (get (C.acquire left lock ~ttl)) in
  assert (C.release left first = Ok false);
  assert (C.acquire left lock ~ttl = Ok None);
  assert (C.release left current = Ok true);
  assert (C.release left current = Ok false)


let () =
  assert (C.limits ~entries:257 ~bytes:100 = Error C.Invalid_input);
  assert (C.ttl_ms 0L = Error C.Invalid_input);
  assert (C.namespace "tenant:forged" = Error C.Invalid_input);
  let store = C.Memory.create (get (C.limits ~entries:2 ~bytes:35)) in
  let a = scope store "a" and b = scope store "b" in
  let value = get (C.Key.text "item") in
  let short = get (C.ttl_ms 10L) and long = get (C.ttl_ms 10_000L) in
  let fill = String.make 20 'x' in
  assert (C.put a value ~ttl:short fill = Ok ());
  assert (C.put b value ~ttl:long fill = Error C.Capacity);
  assert (C.put a value ~ttl:short fill = Ok ());
  Unix.sleepf 0.025;
  assert (C.put b value ~ttl:long fill = Ok ());
  assert (C.get a value = Ok None && C.get b value = Ok (Some fill));
  let counter = get (C.Key.counter "flip") in
  assert (C.increment a counter ~initial:Int64.min_int ~delta:(-1L) ~ttl:long = Error C.Overflow)

let () =
  let module C = Framework_cache in
  let get = Result.get_ok in
  let cache = C.Memory.create (get (C.limits ~entries:4 ~bytes:100)) in
  let a = C.scope cache (get (C.namespace "alpha")) in
  let b = C.scope cache (get (C.namespace "beta")) in
  let ttl = get (C.ttl_ms 30_000L) in
  let tag = get (C.Tag.make "groups") and other = get (C.Tag.make "other") in
  let key = get (C.Key.bool "flag") and unchanged = get (C.Key.bool "unrelated") in
  assert (C.put ~tags:[tag;other] a key ~ttl true = Ok ());
  assert (C.put ~tags:[tag] b key ~ttl false = Ok ());
  assert (C.add a unchanged ~ttl true = Ok true);
  assert (C.touch a key ~ttl = Ok true);
  assert (C.invalidate_tag a tag = Ok 1);
  assert (C.invalidate_tag a other = Ok 0);
  assert (C.get a key = Ok None);
  assert (C.get b key = Ok (Some false));
  assert (C.get a unchanged = Ok (Some true));
  assert (C.put ~tags:[tag;tag] a key ~ttl true = Error C.Invalid_input);
  assert (C.put ~tags:[get (C.Tag.make (String.make 48 'x')); get (C.Tag.make (String.make 48 'y'))]
    a key ~ttl true = Error C.Capacity);
  assert (C.get a key = Ok None)

let () =
  let cache = C.Memory.create (get (C.limits ~entries:1 ~bytes:64)) in
  let a = scope cache "a" and b = scope cache "b" in
  let other_store = scope (C.Memory.create (get (C.limits ~entries:1 ~bytes:64))) "a" in
  let key = get (C.lock_key "renew") in
  let initial = get (C.ttl_ms 300L) and long = get (C.ttl_ms 30_000L)
  and short = get (C.ttl_ms 20L) in
  assert (C.ttl_ms 604_800_001L = Error C.Invalid_input);
  let owner = Option.get (get (C.acquire a key ~ttl:initial)) in
  assert (C.renew b owner ~ttl:long = Error C.Invalid_input);
  assert (C.renew other_store owner ~ttl:long = Error C.Invalid_input);
  assert (C.renew a owner ~ttl:long = Ok true);
  assert (C.renew a owner ~ttl:short = Ok true);
  Unix.sleepf 0.35;
  assert (C.acquire a key ~ttl:long = Ok None);
  assert (C.release a owner = Ok true);
  assert (C.renew a owner ~ttl:long = Ok false);
  let expired = Option.get (get (C.acquire a key ~ttl:short)) in
  Unix.sleepf 0.04;
  assert (C.renew a expired ~ttl:long = Ok false);
  let successor = Option.get (get (C.acquire a key ~ttl:long)) in
  assert (C.renew a expired ~ttl:long = Ok false);
  assert (C.release a expired = Ok false);
  let start = Atomic.make false in
  let race f = Domain.spawn (fun () ->
    while not (Atomic.get start) do Domain.cpu_relax () done;
    f ()) in
  let release = race (fun () -> C.release a successor) in
  let renew = race (fun () -> C.renew a successor ~ttl:long) in
  Atomic.set start true;
  assert (Domain.join release = Ok true);
  assert (Result.is_ok (Domain.join renew));
  assert (C.renew a successor ~ttl:long = Ok false)
