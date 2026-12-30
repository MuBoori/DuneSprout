module Bootstrap = Framework_compute_bootstrap
module Compute = Framework_compute

let usage () =
  prerr_endline "usage: main.exe WORKERS JOBS LIMIT";
  exit 2

let parameters () =
  match Array.to_list Sys.argv with
  | [_; workers; jobs; limit] ->
      (match int_of_string_opt workers, int_of_string_opt jobs, int_of_string_opt limit with
       | Some workers, Some jobs, Some limit
         when workers >= 1 && workers <= 4 && jobs >= workers && jobs <= 256 &&
              limit >= 2 && limit <= 5_000_000 -> workers, jobs, limit
       | _ -> usage ())
  | _ -> usage ()

let () =
  let workers, jobs, limit = parameters () in
  let input = Option.get (Bootstrap.integer ~min:2 ~max:5_000_000) in
  let output = Option.get (Bootstrap.integer ~min:0 ~max:5_000_000) in
  let kernel = Result.get_ok (Bootstrap.job ~name:"primes.count" ~input ~output Prime_kernel.count) in
  Eio_main.run @@ fun env ->
  let domain_mgr = Eio.Stdenv.domain_mgr env in
  Result.get_ok (Bootstrap.with_pool ~domain_mgr ~workers ~max_waiting:0 [Job kernel] (fun pool ->
    let submit _ = Result.get_ok (Compute.run pool kernel limit) in
    let wave requests = Eio.Fiber.List.map ~max_fibers:workers submit requests in
    let expected = List.hd (wave (List.init workers Fun.id)) in
    let wall = Mtime_clock.counter () in
    let cpu = Sys.time () in
    let results = wave (List.init jobs Fun.id) in
    let cpu = Sys.time () -. cpu in
    let wall = Mtime.Span.to_float_ns (Mtime_clock.count wall) /. 1e9 in
    if not (List.for_all ((=) expected) results) then failwith "inconsistent prime count";
    Printf.printf "workers=%d jobs=%d limit=%d primes=%d wall_seconds=%.6f cpu_seconds=%.6f cpu_wall_ratio=%.3f\n"
      workers jobs limit expected wall cpu (cpu /. wall)))
