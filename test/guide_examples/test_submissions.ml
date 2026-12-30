(* The examples of docs/test-clients.md for the log capture and the queue fakes.
   test_guide.py finds each of them here; what is around them makes them run. *)
module D = Queue_declaration
module B = Queue_bootstrap
let get = Result.get_ok
let codec = get (D.Codec.enum [true, "ready"; false, "later"] ~equal:Bool.equal)
let units = get (D.Codec.enum [(), "none"] ~equal:Unit.equal)
let priority = get (D.Queue.make "priority")
let trace = Option.get (Framework_core.Trace_id.Adapter.of_storage (String.make 32 'a'))
let registry jobs = get (B.registry jobs
  (List.map (fun (B.Declare job) -> B.bind job (fun _ _ -> failwith "a fake ran a handler")) jobs))

let test_log () =
  let open Framework_core.Scoped_log.Adapter in
  let run_fixture ~log_sink = lifecycle log_sink ~source:Http ~trace:None Failed in
  let (), (records, dropped) = Result.get_ok
    (Framework_test_log.with_capture ~capacity:16 (fun log_sink -> run_fixture ~log_sink)) in
  assert (dropped = 0);
  assert (Framework_test_log.expect_count records ~source:Http
            (Framework_test_log.Lifecycle Failed) 1 = Ok ())

module Standalone = struct
  let publish submitter operation_id value =
    Queue_submission.submit submitter ~operation_id value ~delay_ms:0L

  let test () =
    let job = get (D.declare ~name:"reports.run" ~version:1 ~codec) in
    let registry = registry [B.Declare job] and operation_id = String.make 32 'a' and value = true in
    let result, records = Result.get_ok
      (Queue_testing.with_fake ~capacity:4 registry job (fun submitter ->
         publish submitter operation_id value)) in
    assert (result = Queue_submission.Accepted);
    assert (List.length records = 1)
end

module Batches = struct
  module Batch = Queue_batch_submission.Routed

  let publish ?trace submitter id ~member ~fallback ~priority =
    Batch.submit ?trace submitter id
      ~members:[Batch.step member true; Batch.step ~destination:priority member false]
      ~on_failure:(Batch.step fallback ()) ()

  let test () =
    let declare name codec = get (D.declare_routed_batch_job ~name ~version:1 ~codec
                                    ~default:D.Queue.default ~allow:[priority]) in
    let member = declare "reports.part" codec and fallback = declare "reports.failed" units in
    let registry = registry [B.Declare member; B.Declare fallback] in
    let id = get (D.Batch_key.id (String.make 24 'a')) in
    let outcome, records = Result.get_ok
      (Queue_testing.Job_batch.Routed.with_fake ~capacity:1 registry (fun submitter ->
         publish ~trace submitter id ~member ~fallback ~priority)) in
    assert (outcome = Queue_batch_submission.Recorded);
    match records with
    | [{members=[_;second]; on_success=None; on_failure=Some _; trace=Some origin; _}] ->
        assert (second.destination = priority && origin = trace)
    | _ -> assert false
end

module Chains = struct
  module Chain = Queue_chain_submission.Routed

  let publish ?trace submitter id ~first ~second ~failure ~priority =
    Chain.submit ?trace submitter id
      ~steps:[Chain.step first true; Chain.step ~destination:priority second false]
      ~on_failure:(Chain.step failure ()) ()

  let test () =
    let declare name codec = get (D.declare_routed_chain_job ~name ~version:1 ~codec
                                    ~default:D.Queue.default ~allow:[priority]) in
    let first = declare "reports.start" codec and second = declare "reports.next" codec in
    let failure = declare "reports.failed" units in
    let registry = registry [B.Declare first; B.Declare second; B.Declare failure] in
    let id = get (D.Chain_key.id (String.make 24 'a')) in
    let outcome, records = Result.get_ok
      (Queue_testing.Chain.Routed.with_fake ~capacity:2 registry (fun submitter ->
         publish ~trace submitter id ~first ~second ~failure ~priority)) in
    assert (outcome = Queue_chain_submission.Recorded);
    match records with
    | [{steps=[head;next]; on_success=None; on_failure=Some fallback; trace=Some origin; _}] ->
        assert (head.job_name = "reports.start" && next.destination = priority &&
                fallback.job_name = "reports.failed" && origin = trace)
    | _ -> assert false
end

let () =
  List.iter (fun test -> test ()) [test_log; Standalone.test; Batches.test; Chains.test];
  print_endline "guide: the examples of the log capture and the queue fakes ran"
