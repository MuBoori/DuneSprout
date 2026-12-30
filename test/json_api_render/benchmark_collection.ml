module J = Framework_core.Json_api

type row = { id : string; name : string; value : int64 }
let rows = List.init 16 (fun index ->
  let item = index + 1 in
  {id=string_of_int item; name="item " ^ string_of_int item; value=Int64.of_int item})
let resource = Result.get_ok (J.resource ~type_:"items" ~id:(fun row -> row.id) [
  J.attribute "name" (fun row -> J.String row.name);
  J.attribute "active" (fun _ -> J.Bool true);
  J.attribute "value" (fun row -> J.Int row.value);
])

let document () = Result.get_ok (J.collection ~max_bytes:16384 resource rows) |> J.body
let run count =
  let bytes = ref 0 in
  for _ = 1 to count do
    bytes := !bytes + String.length (document ())
  done;
  !bytes

let () =
  let iterations, samples = match Array.to_list Sys.argv with
    | [_; iterations; samples] -> int_of_string iterations, int_of_string samples
    | _ -> invalid_arg "usage: benchmark_collection.exe ITERATIONS SAMPLES" in
  if iterations < 1 || iterations > 1_000_000 || samples < 1 || samples > 30 then
    invalid_arg "benchmark sample bounds";
  let first = document () in
  Printf.printf "rows=%d bytes=%d document_digest=%s wc=%d warmup=%d iterations=%d samples=%d\n%!"
    (List.length rows) (String.length first) (Digest.to_hex (Digest.string first))
    Sys.word_size 5_000 iterations samples;
  assert (run 5_000 = 5_000 * String.length first);
  for index = 1 to samples do
    Gc.full_major ();
    let allocated = Gc.allocated_bytes () in
    let wall = Mtime_clock.counter () in
    let cpu = Sys.time () in
    let bytes = run iterations in
    let cpu = Sys.time () -. cpu in
    let nanoseconds = Mtime.Span.to_float_ns (Mtime_clock.count wall) in
    let allocated = Gc.allocated_bytes () -. allocated in
    assert (bytes = iterations * String.length first);
    Printf.printf "sample=%d wall_ns/call=%.1f cpu_ns/call=%.1f allocated_bytes/call=%.1f allocated_words/call=%.1f\n%!"
      index (nanoseconds /. float iterations) (cpu *. 1e9 /. float iterations)
      (allocated /. float iterations) (allocated /. float (iterations * (Sys.word_size / 8)))
  done;
  assert (document () = first)
