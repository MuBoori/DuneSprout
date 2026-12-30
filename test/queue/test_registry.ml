module D = Queue_declaration
open Queue_bootstrap

let ok = function Ok x -> x | Error _ -> Alcotest.fail "expected valid registry input"
let codec = ok (D.Codec.enum [false,"off";true,"on"] ~equal:Bool.equal)
let job name version = ok (D.declare ~name ~version ~codec)
let handler job = bind job (fun _ctx _payload -> Done)
let failure expected = function
  | Error actual when actual = expected -> ()
  | _ -> Alcotest.fail "wrong registration outcome"

let registrations () =
  let first = job "export" 1 and second = job "export" 2 in
  let declared = [Declare second; Declare first] in
  let r = ok (registry declared [handler first; handler second]) in
  Alcotest.(check (list (pair string int))) "stable dispatch order"
    ["export",1; "export",2] (registered_jobs r);
  failure Missing_handler (registry declared [handler first]);
  failure Duplicate_job (registry declared [handler first;handler first]);
  failure Duplicate_job (registry [Declare first; Declare (job "export" 1)] []);
  failure Invalid_declaration (registry [Declare first] [handler (job "export" 1)]);
  failure Invalid_declaration (registry [] [handler first]);
  let jobs = List.init 64 (fun i -> job "export" (i+1)) in
  let assemble jobs = registry (List.map (fun x -> Declare x) jobs) (List.map handler jobs) in
  ignore (ok (assemble jobs));
  failure Invalid_declaration (assemble (second :: jobs));
  let rec cycle = Declare first :: cycle in
  failure Invalid_declaration (registry cycle [])

let () = Alcotest.run "queue registry" ["startup", [
  Alcotest.test_case "exact version and declaration binding" `Quick registrations
]]
