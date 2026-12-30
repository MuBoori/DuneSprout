module Service = Demo_report_service
module Pg = Framework_db.Postgres
module Mono = Eio.Time.Mono
let checked = function Ok x -> x | Error _ -> failwith "benchmark setup failed"
let ms a b = Mtime.Span.to_float_ns (Mtime.span a b) /. 1e6
let () = Eio_main.run @@ fun env ->
  let config = checked (Pg.Config.local_runtime ~user:"framework_producer"
    ~uri:(Sys.getenv "FRAMEWORK_QUEUE_PRODUCER_DATABASE_URL") ()) in
  let clock = Eio.Stdenv.mono_clock env in
  checked (Pg.with_pool ~stdenv:(env :> Caqti_eio.stdenv) config (fun pool ->
    let service = checked (Service.bind ~pool (checked Demo_application_jobs.registry)) in
    let run kind id =
      match kind, Service.status service ~event_id:id Demo_report_plan.Summary with
      | "absent", Service.Not_observed -> ()
      | ("waiting" | "pruned"), Service.Committed [a;b] ->
          let matches (r:Service.delivery) = match kind,r.state,r.receipt_present with
            | "pruned", Service.Pruned,true | "waiting",Live Queue_lifecycle.Waiting,false -> true
            | _ -> false in
          if a.slot <> 0 || b.slot <> 1 || not (matches a && matches b) then failwith "delivery mismatch"
      | _ -> failwith "unexpected event status" in
    for trial = 1 to 3 do
      List.iter (fun (kind,id) ->
        for _warmup = 1 to 3 do run kind id done;
        let start = Mono.now clock in
        let samples = Array.init 64 (fun _ ->
          let began = Mono.now clock in run kind id; ms began (Mono.now clock)) in
        let elapsed = ms start (Mono.now clock) in
        Array.sort Float.compare samples;
        Printf.printf "{\"operation\":\"%s\",\"trial\":%d,\"successes\":64,\"rps\":%.2f,\"p95_ms\":%.3f}\n%!"
          kind trial (64000. /. elapsed) samples.(60))
        ["absent",String.make 24 'f'; "waiting",Printf.sprintf "%024x" 4096; "pruned",Printf.sprintf "%024x" 2048]
    done; Ok ()))
