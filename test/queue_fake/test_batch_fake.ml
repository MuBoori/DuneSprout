module D = Queue_declaration
module B = Queue_bootstrap
module S = Queue_batch_submission
module R = S.Routed
module F = Queue_testing.Job_batch
let get = Result.get_ok
let id = get (D.Batch_key.id (String.make 24 'a'))
let trace = Option.get (Framework_core.Trace_id.Adapter.of_storage (String.make 32 'b'))
let high = get (D.Queue.make "priority")
let low = get (D.Queue.make "bulk")
let codec = get (D.Codec.enum [1,"ready";2,"done"] ~equal:Int.equal)
let batch = get (D.declare_batch_job ~name:"fixture.batch" ~version:1 ~codec)
let named = get (D.declare_routed_batch_job ~name:"fixture.named" ~version:2 ~codec
                   ~default:high ~allow:[D.Queue.default])
let registry jobs = get (B.registry (List.map (fun job -> B.Declare job) jobs)
    (List.map (fun job -> B.bind job (fun _ _ -> failwith "executed batch handler")) jobs))
let ordinary = get (D.declare ~name:"fixture.ordinary" ~version:1 ~codec)
let jobs = registry [batch;named;ordinary]
let s n = S.step batch n
let r ?destination n = R.step ?destination named n
let send ?trace cap = Batch_example.request ?trace cap id ~first:(s 1) ~second:(s 2) ~success:(s 2)
let send_r ?trace cap = Batch_example.routed ?trace ~default:D.Queue.default cap id
  ~first:(r 2) ~second:(r ~destination:high 1) ~failure:(r 1)
let metadata (step:F.member) = step.job_name,step.job_version,step.destination,step.code

let () =
  List.iter (fun capacity ->
    assert (F.with_fake ~capacity jobs ignore = Error Queue_testing.Invalid_capacity);
    assert (F.Routed.with_fake ~capacity jobs ignore = Error Queue_testing.Invalid_capacity)) [0;257];
  let lookalike = get (D.declare_batch_job ~name:"fixture.batch" ~version:1 ~codec) in
  let cap, records = get (F.with_fake ~capacity:2 jobs (fun cap ->
    List.iter (fun members -> assert (S.submit cap id ~members () = S.Invalid))
      [[s 1];List.init 9 (fun _ -> s 1);[s 1;s 3];[s 1;S.step lookalike 1];
       [s 1;S.step ordinary 1];[s 1;S.step named 1]];
    assert (S.submit cap id ~members:[s 1;s 2] ~on_failure:(s 3) () = S.Invalid);
    assert (send ~trace cap = S.Recorded);
    let (), inner = get (F.Routed.with_fake ~capacity:1 jobs (fun inner ->
      List.iter (fun bad -> assert (R.submit inner id ~members:[r 1;bad] () = S.Invalid))
        [r ~destination:low 1; r 3; R.step batch 1];
      assert (R.submit ~default:low inner id ~members:[r 1;r 2] () = S.Invalid);
      assert (send_r inner = S.Recorded);
      assert (send_r ~trace inner = S.Full))) in
    (match inner with
     | [{members=[one;two];on_success=None;on_failure=Some failed;trace=None;routing=F.Named (Some default)}] ->
         assert (default = D.Queue.default);
         assert (List.map metadata [one;two;failed] =
            ["fixture.named",2,D.Queue.default,"done";"fixture.named",2,high,"ready";
             "fixture.named",2,D.Queue.default,"ready"])
     | _ -> assert false);
    assert (send cap = S.Recorded);
    assert (send cap = S.Full);
    cap)) in
  (match records with
   | [{members=[one;two];on_success=Some success;on_failure=None;trace=Some origin;routing=F.Default};
      {trace=None;_}] ->
       assert (origin = trace && List.map metadata [one;two;success] =
         ["fixture.batch",1,D.Queue.default,"ready";"fixture.batch",1,D.Queue.default,"done";
          "fixture.batch",1,D.Queue.default,"done"])
   | _ -> assert false);
  assert (send cap = S.Closed);
  let saved = ref None in
  (try ignore (F.Routed.with_fake ~capacity:2 jobs (fun cap -> saved := Some cap; raise Exit));
       assert false with Exit -> ());
  assert (send_r (Option.get !saved) = S.Closed);
  let results,records = get (F.with_fake ~capacity:2 jobs (fun cap ->
    List.init 5 (fun _ -> Domain.spawn (fun () -> send cap)) |> List.map Domain.join)) in
  assert (List.length records = 2 && List.length (List.filter ((=) S.Recorded) results) = 2
          && List.length (List.filter ((=) S.Full) results) = 3)

let () =
  let (),snapshot = get (F.Routed.with_fake ~capacity:256 jobs (fun cap ->
    let members = List.init D.Batch_key.max_members (fun _ -> r 1) in
    assert (R.submit ~trace cap id ~members ~on_success:(r 2) ~on_failure:(r 1) () = S.Recorded))) in
  (match snapshot with
   | [{routing=F.Named None;members;on_success=Some success;on_failure=Some failure;trace=Some origin}] ->
       assert (origin = trace && success.code = "done" && failure.code = "ready");
       assert (List.length members = 8 && List.for_all (fun (m:F.member) -> m.destination = high) members)
   | _ -> assert false);
  (* Return while a codec runs in a different domain. Closure wins before
     validation finishes and the caller cannot change the final snapshot. *)
  let started = Semaphore.Binary.make false and finish = Semaphore.Binary.make false in
  let equal a b =
    Semaphore.Binary.release started;
    Semaphore.Binary.acquire finish;
    a = b in
  let codec = get (D.Codec.enum [1,"ready"] ~equal) in
  let slow = get (D.declare_batch_job ~name:"fixture.slow" ~version:1 ~codec) in
  let child,items = get (F.with_fake ~capacity:1 (registry [slow;batch]) (fun cap ->
    let child = Domain.spawn (fun () -> S.submit cap id ~members:[S.step slow 1;s 1] ()) in
    Semaphore.Binary.acquire started;
    child)) in
  Semaphore.Binary.release finish;
  assert (Domain.join child = S.Closed && items = [])

let escaped_trace ~raise_callback =
  let weak = Weak.create 1 and captured_registry = Weak.create 1 and escaped = ref None in
  let declared = registry [batch] in
  Weak.set captured_registry 0 (Some declared);
  let record cap =
    escaped := Some cap;
    let trace = Option.get (Framework_core.Trace_id.Adapter.of_storage (String.make 32 'c')) in
    Weak.set weak 0 (Some trace);
    assert (send ~trace cap = S.Recorded);
    if raise_callback then raise Exit in
  (try ignore (F.with_fake ~capacity:1 declared record) with Exit -> ());
  Option.get !escaped,weak,captured_registry

let () =
  List.iter (fun raise_callback ->
    let escaped,trace,captured_registry = escaped_trace ~raise_callback in
    Gc.full_major ();
    assert (not (Weak.check trace 0) && not (Weak.check captured_registry 0));
    assert (send escaped = S.Closed)) [false;true]
