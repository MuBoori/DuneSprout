module D = Queue_declaration
module B = Queue_bootstrap
module S = Queue_chain_submission
module R = S.Routed
module F = Queue_testing.Chain
let get = Result.get_ok
let id = get (D.Chain_key.id (String.make 24 'a'))
let trace = Option.get (Framework_core.Trace_id.Adapter.of_storage (String.make 32 'c'))
let high = get (D.Queue.make "priority")
let low = get (D.Queue.make "bulk")
let codec = get (D.Codec.enum [1,"first";2,"next"] ~equal:Int.equal)
let job = get (D.declare_chain_job ~name:"fixture.chain" ~version:1 ~codec)
let named = get (D.declare_routed_chain_job ~name:"fixture.named" ~version:2 ~codec
                   ~default:high ~allow:[D.Queue.default])
let batch = get (D.declare_batch_job ~name:"fixture.batch" ~version:1 ~codec)
let registry jobs = get (B.registry (List.map (fun j -> B.Declare j) jobs)
    (List.map (fun j -> B.bind j (fun _ _ -> failwith "executed chain handler")) jobs))
let jobs = registry [job;named;batch]
let send ?trace cap =
  Chain_example.publish ?trace cap id ~first:job ~value:1 ~following:[S.step job 2]
    ~on_success:(S.step job 2) ()
let routed ?trace ?default cap =
  Chain_example.routed ?trace ?default cap id ~first:named ~value:2 ~second:named ~next:1
    ~destination:D.Queue.default ~on_failure:(R.step ~destination:high named 1) ()
let metadata (s:F.step) = s.job_name,s.job_version,s.code,s.destination

let () =
  assert (F.with_fake ~capacity:0 jobs ignore = Error Queue_testing.Invalid_capacity);
  assert (F.Routed.with_fake ~capacity:257 jobs ignore = Error Queue_testing.Invalid_capacity);
  let lookalike = get (D.declare_chain_job ~name:"fixture.chain" ~version:1 ~codec) in
  let escaped,records = get (F.with_fake ~capacity:2 jobs (fun cap ->
    let step = S.step job 1 in
    List.iter (fun steps -> assert (S.submit cap id ~steps () = S.Invalid))
      [[step];List.init 9 (fun _ -> step);[step;S.step job 3];[step;S.step named 1];
       [step;S.step batch 1];[step;S.step lookalike 1]];
    assert (S.submit cap id ~steps:[step;step] ~on_failure:(S.step named 1) () = S.Invalid);
    assert (send ~trace cap = S.Recorded);
    let (),inside = get (F.Routed.with_fake ~capacity:2 jobs (fun nested ->
      let steps = [R.step named 1;R.step named 2] in
      assert (R.submit ~default:low nested id ~steps () = S.Invalid);
      assert (R.submit nested id ~steps ~on_success:(R.step ~destination:low named 2) () = S.Invalid);
      assert (routed nested = S.Recorded);
      assert (routed ~trace ~default:D.Queue.default nested = S.Recorded);
      assert (routed nested = S.Full))) in
    (match inside with
     | [{routing=F.Named None;steps=[a;b];on_failure=Some failed;on_success=None;trace=None};
        {routing=F.Named (Some default);steps=first::_;trace=Some origin;_}] ->
         assert (metadata a = ("fixture.named",2,"next",high));
         assert (metadata b = ("fixture.named",2,"first",D.Queue.default));
         assert (metadata failed = ("fixture.named",2,"first",high));
         assert (origin = trace && default = D.Queue.default && first.destination = default)
     | _ -> assert false);
    assert (send cap = S.Recorded);
    assert (send cap = S.Full);
    cap)) in
  (match records with
   | [{routing=F.Default;steps=[a;b];on_success=Some succeeded;on_failure=None;trace=Some origin};
      {trace=None;_}] ->
       assert (List.map metadata [a;b;succeeded] = [
         "fixture.chain",1,"first",D.Queue.default; "fixture.chain",1,"next",D.Queue.default;
         "fixture.chain",1,"next",D.Queue.default] && origin = trace)
   | _ -> assert false);
  assert (send escaped = S.Closed);
  let escaped = ref None in
  (try ignore (F.Routed.with_fake ~capacity:1 jobs (fun cap -> escaped := Some cap; raise Exit));
       assert false with Exit -> ());
  assert (routed (Option.get !escaped) = S.Closed);
  let outcomes,items = get (F.with_fake ~capacity:1 jobs (fun cap ->
    List.init 4 (fun _ -> Domain.spawn (fun () -> send cap)) |> List.map Domain.join)) in
  assert (List.length items = 1 && List.length (List.filter ((=) S.Recorded) outcomes) = 1 &&
          List.length (List.filter ((=) S.Full) outcomes) = 3)

let () =
  (* The maximum-length request preserves step order and both callback slots. *)
  let steps = List.init D.Chain_key.max_steps (fun i -> S.step job (1 + i mod 2)) in
  let _,records = get (F.with_fake ~capacity:256 jobs (fun cap ->
    assert (S.submit cap id ~steps ~on_success:(S.step job 2) ~on_failure:(S.step job 1) () = S.Recorded))) in
  (match records with
   | [{steps;on_success=Some yes;on_failure=Some no;_}] ->
       assert (List.map (fun (s:F.step) -> s.code) steps =
         ["first";"next";"first";"next";"first";"next";"first";"next"]);
       assert (yes.code = "next" && no.code = "first")
   | _ -> assert false);
  (* End the scope while another domain is inside a declaration's codec. *)
  let entered = Semaphore.Binary.make false and resume = Semaphore.Binary.make false in
  let equal a b = Semaphore.Binary.release entered; Semaphore.Binary.acquire resume; a = b in
  let codec = get (D.Codec.enum [1,"ready"] ~equal) in
  let slow = get (D.declare_chain_job ~name:"fixture.slow" ~version:1 ~codec) in
  let child,seen = get (F.with_fake ~capacity:1 (registry [slow;job]) (fun cap ->
    let child = Domain.spawn (fun () -> S.submit cap id ~steps:[S.step slow 1;S.step job 2] ()) in
    Semaphore.Binary.acquire entered; child)) in
  Semaphore.Binary.release resume;
  assert (Domain.join child = S.Closed && seen = [])
