module D = Queue_declaration
module B = Queue_bootstrap
module Batch = Queue_producer.Job_batch
module Routed = Batch.Routed
let ok = Result.get_ok
let codec = ok (D.Codec.enum [(),"work"] ~equal:(fun () () -> true))
let default = D.Queue.default
let priority = ok (D.Queue.make "priority")
let bulk = ok (D.Queue.make "bulk")
let member = ok (D.declare_routed_batch_job ~name:"fixture.member" ~version:65535
  ~codec ~default ~allow:[priority])
let callback = ok (D.declare_routed_batch_job ~name:"fixture.callback" ~version:1
  ~codec ~default:bulk ~allow:[priority])
let ordinary = ok (D.declare_batch_job ~name:"fixture.ordinary" ~version:1 ~codec)
let declarations = [member;callback;ordinary]
let registry = ok (B.registry (List.map (fun job -> B.Declare job) declarations)
  (List.map (fun job -> B.bind job (fun _ _ -> B.Done)) declarations))
let () =
  assert (D.Storage.version member = 262140L);
  assert (D.Storage.version callback = 196606L);
  assert (D.Storage.decode_version 196606L = None);
  assert (D.Storage.decode_routed_chain_version 196606L = None);
  assert (D.Storage.decode_routed_batch_version 196605L = None);
  assert (D.Storage.decode_routed_batch_version 196606L = Some 1);
  assert (D.Storage.decode_routed_batch_version 262140L = Some 65535);
  assert (D.Storage.decode_routed_batch_version 262141L = None);
  let members = [Routed.step member (); Routed.step ~destination:priority member ()] in
  let on_success = Routed.step ~destination:bulk callback () in
  assert (Result.is_ok (Routed.plan registry ~default ~members ~on_success ()));
  assert (Result.is_error (Routed.plan registry ~default ~members ~on_success:(Routed.step callback ()) ()));
  assert (Result.is_error (Routed.plan registry ~default:bulk ~members ()));
  assert (Result.is_error (Routed.plan registry ~members:[Routed.step ordinary ();Routed.step member ()] ()));
  assert (Result.is_error (Batch.plan registry ~members:[Batch.Step(member,());Batch.Step(member,())] ()))
