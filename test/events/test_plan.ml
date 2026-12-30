module E = Event_bootstrap
module P = Event_plan
module Q = Queue_bootstrap
module D = Demo_report_plan
let ok = Result.get_ok
let empty = ok (E.registry [] [] [])
let queue jobs =
  ok (Q.registry (List.map (fun job -> Q.Declare job) jobs)
    (List.map (fun job -> Q.bind job (fun _ _ -> failwith "inspection invoked a handler")) jobs))
let event () = ok (E.enum ~name:"alpha.event" ~version:1 [true,"yes"; false,"no"] ~equal:Bool.equal)
let delivery ?(name="listener.one") ?(slot=0) ?(order=10) ?(job_name="one.work") source =
  ok (P.delivery source ~name ~version:1 ~slot ~order ~job_name ~job_version:1)
let is_error expected = function Error actual -> expected = actual | Ok _ -> false
let check label = Alcotest.(check bool) label true

let validation () =
  let e = event () in
  let d = delivery e in
  List.iter (fun second -> check "listener identity collision"
    (is_error E.Duplicate (P.make e [d;second]))) [
    delivery ~slot:1 ~order:20 ~job_name:"other" e;
    delivery ~name:"other" ~order:20 ~job_name:"other" e;
    delivery ~name:"other" ~slot:1 ~job_name:"other" e;
    delivery ~name:"other" ~slot:1 ~order:20 e];
  check "another event handle" (is_error E.Foreign_declaration (P.make (event ()) [d]));
  check "empty plan" (is_error E.Limit (P.make e []));
  check "oversize" (is_error E.Limit (P.make e (List.init 9 (fun _ -> d))));
  let p = ok (P.make e [d]) in
  let impostor = delivery e in
  let jobs = queue [P.job impostor] in
  check "job witness" (not (P.checked jobs p));
  check "unbound job" (is_error E.Missing_binding (P.catalog ~synchronous:empty ~jobs [Plan p]));
  check "repeated plan" (is_error E.Duplicate
    (P.catalog ~synchronous:empty ~jobs:(queue [P.job d]) [Plan p;Plan p]))

let mixed () =
  let e = event () in
  let queued = delivery ~slot:1 ~order:0 e in
  let plan = ok (P.make e [queued]) in
  let sync ~order source =
    let s = ok (E.listener source ~name:"observer" ~version:2 ~slot:2 ~order) in
    ok (E.registry [Event source] [Listener s] [E.bind s (fun _ -> failwith "inspection invoked a handler")]) in
  let jobs = queue [P.job queued] in
  let catalog synchronous = P.catalog ~synchronous ~jobs [Plan plan] in
  check "foreign source with identical name" (is_error E.Foreign_declaration (catalog (sync ~order:20 (event ()))));
  check "ambiguous combined order" (is_error E.Duplicate (catalog (sync ~order:0 e)));
  match P.descriptions (ok (catalog (sync ~order:20 e))) with
  | [{name="alpha.event"; codes=["no";"yes"]; listeners=[
      {name="listener.one"; mode=Queued {job_name="one.work"; job_version=1}; _};
      {name="observer"; mode=Synchronous; _}]; _}] -> ()
  | _ -> Alcotest.fail "ordered checked metadata"

let demo () =
  let jobs = queue [D.audit_job;D.index_job] in
  check "compiled demo" (P.checked jobs D.plan);
  Alcotest.(check (list int)) "permanent slots" [0;1] (List.map P.slot (P.deliveries D.plan));
  check "same enum" (D.decode (D.encode D.Count) = Some D.Count);
  check "same event" (E.same_event (P.event D.plan) D.event)

let () = Alcotest.run "checked event plans" [
  "plans", ["validation", `Quick, validation; "mixed", `Quick, mixed; "demo", `Quick, demo]]
