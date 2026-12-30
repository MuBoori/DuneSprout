module Pg = Framework_db.Postgres
module D = Queue_declaration
module B = Queue_bootstrap
module P = Queue_producer
module W = Queue_worker
module L = Queue_lifecycle

let checked = function Ok value -> value | Error _ -> failwith "queue benchmark operation failed"

let pool stdenv login variable f =
  let uri = Sys.getenv variable in
  let config = checked (Pg.Config.local_runtime ~user:login ~uri ()) in
  checked (Pg.with_pool ~stdenv config (fun pool -> Ok (f pool)))

let () = Eio_main.run @@ fun env ->
  let stdenv = (env :> Caqti_eio.stdenv) in
  let clock = Eio.Stdenv.mono_clock env in
  let now () = Eio.Time.Mono.now clock in
  let micros first last = Mtime.Span.to_float_ns (Mtime.span first last) /. 1000. in
  let codec = checked (D.Codec.enum ~equal:(=) [(),"summary"]) in
  let plain = checked (D.declare ~name:"bench.ordinary" ~version:1 ~codec) in
  let scope = checked (D.Uniqueness_scope.make "bench") in
  let unique = checked (D.declare_unique_job ~name:"bench.reserved" ~version:1 ~codec
                          ~scope:(fun () -> scope)) in
  let handler job = B.bind job (fun context () ->
    if B.record_receipt context then B.Done else B.Retry) in
  let registry = checked (B.registry [B.Declare plain; B.Declare unique] [handler plain; handler unique]) in
  pool stdenv "framework_producer" "BENCH_PRODUCER_URI" @@ fun producer_pool ->
  pool stdenv "framework_worker" "BENCH_WORKER_URI" @@ fun worker_pool ->
  let producer job = checked (P.bind ~pool:producer_pool registry job Work_item_repository.adapter) in
  let ordinary = producer plain and reserved = producer unique in
  let worker = checked (W.create ~pool:worker_pool registry
    [W.Register (plain, Demo_work_effect.prepare); W.Register (unique, Demo_work_effect.prepare)]) in
  let next = ref 0 in
  let measure round count job service =
    for _sample = 1 to count do
      incr next;
      let operation_id = Printf.sprintf "%032x" !next in
      let start = now () in
      (match P.submit service ~operation_id () ~delay_ms:0L with
       | P.Committed {phase=L.Waiting;receipt_present=false} -> ()
       | _ -> failwith "submission was not committed");
      let admitted = now () in
      (match checked (W.claim_one worker ~name:(D.name job) ~version:1) with
       | W.Acquired lease ->
           (match checked (W.perform lease) with
            | W.Handled B.Done -> () | _ -> failwith "missing effect");
           (match checked (W.settle lease `Succeeded) with
            | W.Current -> () | W.Lost -> failwith "lost job")
       | _ -> failwith "missing job");
      let finished = now () in
      Printf.printf "%d %s %.3f %.3f\n" round (D.name job)
        (micros start admitted) (micros admitted finished)
    done in
  for round = 0 to 4 do
    let block job service = measure round (if round = 0 then 6 else 24) job service in
    if round mod 2 = 0 then (block plain ordinary; block unique reserved)
    else (block unique reserved; block plain ordinary)
  done
