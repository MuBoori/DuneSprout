module D = Queue_declaration
module B = Queue_bootstrap
module F = Queue_testing
module S = Queue_submission
let get = Result.get_ok
let key = String.make 32 'a'
let high = get (D.Queue.make "urgent")
let codec = get (D.Codec.enum [1,"ready"] ~equal:Int.equal)
let ordinary = get (D.declare ~name:"fixture.run" ~version:1 ~codec)
let routed = get (D.declare_routed_job ~name:"fixture.run" ~version:2 ~codec
                    ~default:high ~allow:[D.Queue.default] ())
let chain = get (D.declare_chain_job ~name:"fixture.chain" ~version:1 ~codec)
let routed_chain = get (D.declare_routed_chain_job ~name:"fixture.routed_chain" ~version:1 ~codec
                          ~default:high ~allow:[])
let batch = get (D.declare_batch_job ~name:"fixture.batch" ~version:1 ~codec)
let routed_batch = get (D.declare_routed_batch_job ~name:"fixture.routed_batch" ~version:1 ~codec
                          ~default:high ~allow:[])
let delivery = get (D.declare_event_job ~slot:1 ~name:"fixture.event" ~version:1 ~codec)
let registry jobs = get (B.registry (List.map (fun j -> B.Declare j) jobs)
    (List.map (fun j -> B.bind j (fun _ _ -> failwith "fake ran handler")) jobs))
let jobs = registry [ordinary;routed;chain;routed_chain;batch;routed_batch;delivery]
let send ?(operation_id=key) ?(delay_ms=0L) cap value =
  Submission_example.request cap ~operation_id value ~delay_ms

let () =
  let lookalike = get (D.declare ~name:"fixture.run" ~version:1 ~codec) in
  List.iter (fun job -> assert (F.with_fake ~capacity:1 jobs job ignore = Error F.Invalid_declaration))
    [lookalike;chain;routed_chain;batch;routed_batch;delivery];
  List.iter (fun capacity -> assert (F.with_fake ~capacity jobs ordinary ignore = Error F.Invalid_capacity))
    [-1;0;257];
  assert (F.with_fake ~destination:high ~capacity:1 jobs ordinary ignore = Error F.Invalid_declaration);
  assert (F.with_fake ~destination:(get (D.Queue.make "elsewhere")) ~capacity:1 jobs routed ignore
          = Error F.Invalid_declaration);
  let escaped, items = get (F.with_fake ~capacity:2 jobs routed (fun cap ->
    assert (send cap 0 = S.Invalid);
    List.iter (fun delay_ms -> assert (send ~delay_ms cap 1 = S.Invalid)) [-1L;2678400001L];
    List.iter (fun operation_id -> assert (send ~operation_id cap 1 = S.Invalid))
      [""; String.make 32 'A'; String.make 31 'a'];
    assert (send cap 1 = S.Accepted);
    let (), nested = get (F.with_fake ~capacity:1 ~destination:D.Queue.default jobs routed (fun inner ->
      assert (send inner 1 = S.Accepted))) in
    assert ((List.hd nested).destination = D.Queue.default);
    assert (send ~delay_ms:2678400000L cap 1 = S.Accepted);
    assert (send cap 1 = S.Full);
    cap)) in
  assert (List.map (fun (r:F.recording) -> r.job_name,r.job_version,r.destination,r.code,r.delay_ms) items =
          ["fixture.run",2,high,"ready",0L; "fixture.run",2,high,"ready",2678400000L]);
  assert (send escaped 1 = S.Closed);
  let escaped = ref None in
  (try ignore (F.with_fake ~capacity:1 jobs ordinary (fun cap -> escaped := Some cap; raise Exit)); assert false
   with Exit -> ());
  assert (send (Option.get !escaped) 1 = S.Closed);
  let results, items = get (F.with_fake ~capacity:2 jobs ordinary (fun cap ->
    List.init 5 (fun _ -> Domain.spawn (fun () -> send cap 1)) |> List.map Domain.join)) in
  assert (List.length (List.filter ((=) S.Accepted) results) = 2);
  assert (List.length (List.filter ((=) S.Full) results) = 3 && List.length items = 2);
  (* A codec in flight when the callback returns cannot append afterwards. *)
  let started = Semaphore.Binary.make false and finish = Semaphore.Binary.make false in
  let equal a b =
    Semaphore.Binary.release started;
    Semaphore.Binary.acquire finish;
    a = b in
  let codec = get (D.Codec.enum [1,"ready"] ~equal) in
  let job = get (D.declare ~name:"fixture.concurrent" ~version:1 ~codec) in
  let child, items = get (F.with_fake ~capacity:1 (registry [job]) job (fun cap ->
    let child = Domain.spawn (fun () -> send cap 1) in
    Semaphore.Binary.acquire started;
    child)) in
  Semaphore.Binary.release finish;
  assert (Domain.join child = S.Closed && items = [])
