module Pg = Framework_db.Postgres
module D = Queue_declaration
module B = Queue_bootstrap
module P = Queue_producer
module C = P.Chain
module W = Queue_worker

let checked = function Ok value -> value | Error _ -> failwith "benchmark operation failed"

let with_pool stdenv role uri_var f =
  let config = checked (Pg.Config.local_runtime ~user:role ~uri:(Sys.getenv uri_var) ()) in
  checked (Pg.with_pool ~stdenv config (fun pool -> Ok (f pool)))

let settle worker job =
  match checked (W.claim_one worker ~name:(D.name job) ~version:(D.version job)) with
  | W.Acquired lease ->
      (match checked (W.perform lease) with
       | W.Handled B.Done -> ()
       | _ -> failwith "business effect missing");
      (match checked (W.settle lease `Succeeded) with
       | W.Current -> () | W.Lost -> failwith "lost settlement")
  | _ -> failwith "worker could not claim next job"

type submission = Ordinary | Ordered of C.plan | With_callback of C.plan

let () = Eio_main.run @@ fun env ->
  let stdenv = (env :> Caqti_eio.stdenv) in
  let clock = Eio.Stdenv.mono_clock env in
  let now () = Eio.Time.Mono.now clock in
  let ms a b = Mtime.Span.to_float_ns (Mtime.span a b) /. 1e6 in
  let codec = checked (D.Codec.enum ~equal:(=) [(), "summary"]) in
  let plain = checked (D.declare ~name:"bench.ordinary" ~version:1 ~codec)
  and step = checked (D.declare_chain_job ~name:"bench.ordered" ~version:1 ~codec) in
  let bind job = B.bind job (fun context () -> if B.record_receipt context then B.Done else B.Retry) in
  let registry = checked (B.registry [B.Declare plain; B.Declare step] [bind plain; bind step]) in
  with_pool stdenv "framework_producer" "BENCH_PRODUCER_URI" @@ fun producer_pool ->
  with_pool stdenv "framework_worker" "BENCH_WORKER_URI" @@ fun worker_pool ->
  let adapter = Work_item_repository.adapter in
  let producer = checked (P.bind ~pool:producer_pool registry plain adapter) in
  let worker = checked (W.create ~pool:worker_pool registry
    [W.Register (plain, Demo_work_effect.prepare); W.Register (step, Demo_work_effect.prepare)]) in
  let sequence = ref 0 in
  let group round size submission =
    let mode, job, expected_steps = match submission with
      | Ordinary -> "ordinary", plain, size
      | Ordered _ -> "ordered", step, size
      | With_callback _ -> "callback", step, size - 1 in
    incr sequence;
    let ids = List.init size (fun i -> Printf.sprintf "%030x%02x" !sequence i) in
    let id = checked (D.Chain_key.id (Printf.sprintf "%024x" !sequence)) in
    let start = now () in
    (match submission with
     | Ordered plan | With_callback plan ->
       (match C.submit ~pool:producer_pool ~adapter id plan with
       | C.Observed (C.Waiting :: rest) when List.length rest = expected_steps - 1
              && List.for_all ((=) C.Dormant) rest -> ()
       | _ -> failwith "ordered admission failed")
     | Ordinary -> List.iter (fun operation_id ->
       match P.submit producer ~operation_id () ~delay_ms:0L with
       | P.Committed {phase=Queue_lifecycle.Waiting;receipt_present=false} -> ()
       | _ -> failwith "ordinary admission failed") ids);
    let admitted = now () in
    for _i = 1 to size do settle worker job done;
    let finished = now () in
    Printf.printf "%d %d %s %.6f %.6f\n" round size mode
      (ms start admitted) (ms admitted finished) in
  let callbacks = match Array.to_list Sys.argv with
    | [_] -> false | [_; "--callbacks"] -> true | _ -> invalid_arg "unexpected arguments" in
  let step = C.Step (step, ()) in
  let steps count = List.init count (fun _ -> step) in
  for round = 0 to 4 do
    let sizes = if callbacks then [3;5;8] else [2;4;8] in
    let sizes = if round mod 2 = 0 then sizes else List.rev sizes in
    List.iter (fun size ->
      let reference = Ordered (checked (C.plan registry (steps size))) in
      let comparison = if callbacks then
          With_callback (checked (C.plan_with_callbacks registry ~on_success:step (steps (size - 1))))
        else Ordinary in
      let run = group round size in
      for sample = 1 to (if round = 0 then 2 else 12) do
        if (sample + round) mod 2 = 0 then (run reference; run comparison)
        else (run comparison; run reference)
      done) sizes
  done
