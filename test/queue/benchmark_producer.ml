module Pg = Framework_db.Postgres
module Submit = Demo_work_submission
module Mono = Eio.Time.Mono

let checked = function Ok value -> value | Error _ -> failwith "producer benchmark setup"
let milliseconds first last = Mtime.Span.to_float_ns (Mtime.span first last) /. 1_000_000.

let () = Eio_main.run @@ fun env ->
  let uri = Sys.getenv "FRAMEWORK_QUEUE_PRODUCER_DATABASE_URL" in
  let config = checked (Pg.Config.local_runtime ~user:"framework_producer" ~uri ()) in
  let clock = Eio.Stdenv.mono_clock env in
  checked (Pg.with_pool ~stdenv:(env :> Caqti_eio.stdenv) config (fun pool ->
    let service = checked (Submit.bind ~pool (checked Demo_work_registry.registry)) in
    let next_id = ref 0 in
    List.iter (fun fibers ->
      for trial = 0 to 3 do
        let size = if trial = 0 then 8 else 96 in
        let latencies = Array.make size 0. in
        let successful = ref 0 in
        let first = Mono.now clock in
        Eio.Fiber.List.iter (fun () ->
          for _request = 1 to size / fibers do
            let operation_id = Printf.sprintf "e%031x" !next_id in
            incr next_id;
            let began = Mono.now clock in
            match Submit.submit service ~operation_id Submit.Summary ~delay_ms:0L with
            | Submit.Committed {phase=Queue_lifecycle.Waiting; receipt_present=false} ->
                latencies.(!successful) <- milliseconds began (Mono.now clock);
                incr successful
            | _ -> ()
          done) (List.init fibers (fun _ -> ()));
        let elapsed = milliseconds first (Mono.now clock) in
        let samples = Array.sub latencies 0 !successful in
        Array.sort Float.compare samples;
        let p95 = if !successful = 0 then "null" else
          Printf.sprintf "%.3f" samples.((95 * !successful + 99) / 100 - 1) in
        Printf.printf
          "{\"fibers\":%d,\"trial\":%d,\"attempts\":%d,\"successes\":%d,\"successful_rps\":%.2f,\"p95_ms\":%s}\n%!"
          fibers trial size !successful (float_of_int !successful *. 1000. /. elapsed) p95
      done) [1; 2; 4];
    Ok ()))
