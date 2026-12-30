module E = Event_bootstrap
module Plan = Event_plan
module Q = Queue_bootstrap
let ok = Result.get_ok

let catalog reverse =
  let order list = if reverse then List.rev list else list in
  let event version values = ok (E.enum ~name:"fixture.changed" ~version
    (order values) ~equal:Bool.equal) in
  let v1 = event 1 [true,"yes";false,"no"] and v2 = event 2 [true,"enable";false,"disable"] in
  let synchronous e name slot rank = ok (E.listener e ~name ~version:2 ~slot ~order:rank) in
  let early = synchronous v1 "prepare" 5 10 and late = synchronous v1 "finish" 0 30 in
  let newest = synchronous v2 "validate" 3 4 in
  let called = ref false in
  let binding s = E.bind s (fun _ -> called := true; E.Accept) in
  let sync = ok (E.registry (order [E.Event v2;E.Event v1])
    (order [E.Listener late;E.Listener newest;E.Listener early])
    (order [binding newest;binding early;binding late])) in
  let delivery e name version slot rank job_version = ok (Plan.delivery e ~name ~version
    ~slot ~order:rank ~job_name:("jobs." ^ name) ~job_version) in
  let middle = delivery v1 "index" 3 1 20 6 and last = delivery v1 "audit" 2 7 40 5 in
  let first = delivery v2 "record" 4 6 1 9 in
  let jobs = order (List.map Plan.job [last;first;middle]) in
  let registered = ok (Q.registry (List.map (fun j -> Q.Declare j) jobs)
    (List.map (fun j -> Q.bind j (fun _ _ -> called := true; Q.Done)) jobs)) in
  let plans = order [Plan.Plan (ok (Plan.make v2 [first]));Plan.Plan (ok (Plan.make v1 (order [last;middle])))] in
  let catalog = ok (Plan.catalog ~synchronous:sync ~jobs:registered plans) in
  let descriptors = Plan.descriptions catalog in
  assert (not !called);
  catalog,descriptors

let () =
  let catalog_a,descriptions = catalog false and catalog_b,reversed = catalog true in
  assert (descriptions = reversed);
  let json catalog = Yojson.Basic.to_string (`List (Event_discovery.entries catalog)) in
  assert (json catalog_a = json catalog_b);
  print_endline (json catalog_a);
  let listener (l:Plan.listener) =
    l.name,l.version,l.slot,l.order,(match l.mode with Synchronous -> None | Queued job -> Some (job.job_name,job.job_version)) in
  let event (e:Plan.description) = e.name,e.version,e.codes,e.max_bytes,List.map listener e.listeners in
  assert (List.map event descriptions = [
    "fixture.changed",1,["no";"yes"],32,[
      "prepare",2,5,10,None; "index",3,1,20,Some ("jobs.index",6);
      "finish",2,0,30,None; "audit",2,7,40,Some ("jobs.audit",5)];
    "fixture.changed",2,["disable";"enable"],32,[
      "record",4,6,1,Some ("jobs.record",9); "validate",2,3,4,None]])
