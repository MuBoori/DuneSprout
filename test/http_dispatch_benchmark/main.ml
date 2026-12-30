open Framework_http
open Framework_http_internal

let route i =
  let name = "route" ^ string_of_int i in
  let path = Result.get_ok (Framework_core.Safe_url.of_string ("/" ^ name)) in
  let endpoint = Result.get_ok (Http.public_get ~name ~path ~reason:"public benchmark fixture") in
  let body = String.make 128 'x' in
  Http.route endpoint (fun () () -> Http.text body)

let measure clock iterations =
  let app = Result.get_ok (Http.create (List.init 64 route)) in
  let peer = `Tcp (Eio.Net.Ipaddr.V4.loopback, 1) in
  let ingress = Ingress.make ~meth:"GET" ~target:"/route63" ~headers:[] ~body:"" ~peer in
  let dispatch write =
    let expires = Option.get (Mtime.add_span (Eio.Time.Mono.now clock) Mtime.Span.s) in
    Scope.with_request ~clock ~expires (fun scope ->
      Dispatch.dispatch_and_write app scope ingress (Output.create ~write)) in
  let expected = ref None in
  dispatch (fun ~claim wire -> claim (); expected := Some wire);
  let expected = Option.get !expected in
  if not (String.starts_with ~prefix:"HTTP/1.1 200 " expected.head)
     || expected.body <> String.make 128 'x' then failwith "unexpected fixture response";
  let delivered = ref 0 in
  let write ~claim (wire : Reply.wire) =
    claim ();
    if wire <> expected then failwith "response changed";
    incr delivered in
  for _ = 1 to 10000 do dispatch write done;
  Gc.full_major ();
  let allocated = Gc.allocated_bytes () and started = Sys.time () in
  for _ = 1 to iterations do dispatch write done;
  let cpu = Sys.time () -. started in
  let bytes = Gc.allocated_bytes () -. allocated in
  if !delivered <> iterations + 10000 then failwith "delivery count mismatch";
  Printf.printf "{\"requests\":%d,\"process_cpu_seconds\":%.6f,\"managed_bytes_per_request\":%.1f}\n"
    iterations cpu (bytes /. float_of_int iterations)

let () =
  let iterations = match Array.to_list Sys.argv with
    | [_] -> 500000
    | [_; count] -> (match int_of_string_opt count with
        | Some n when n >= 1 && n <= 10000000 -> n
        | _ -> invalid_arg "iterations must be in 1..10000000")
    | _ -> invalid_arg "expected an optional iteration count" in
  Eio_main.run (fun env -> measure (Eio.Stdenv.mono_clock env) iterations)
