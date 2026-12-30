module Current = Framework_http_internal.Request_head
let get = ["GET /api/text/63 HTTP/1.1"; "Host: 127.0.0.1:8080";
  "Accept: */*"; "User-Agent: matched-framework-benchmark/1"]
let fixtures = [
  "get", get;
  "headers", get @ ["Cookie: session=synthetic"; "Accept-Language: en-US";
    "X-Request-Id: local"; "Connection: keep-alive"; "X-Empty:"; "X-Mixed:\t a b\t"];
  "post", ["POST /login HTTP/1.1"; "Host: 127.0.0.1:8080";
    "Origin: http://127.0.0.1:8080"; "Content-Type: application/x-www-form-urlencoded";
    "Content-Length: 64"; "Cookie: owner=synthetic"];
  "reject", get @ ["Content-Length: 0"; "Content-Length: 1"]]

let () =
  let variant, name, iterations = match Array.to_list Sys.argv with
    | [_; variant; name; n] -> variant, name, int_of_string n
    | _ -> invalid_arg "parser_bench baseline|candidate CASE ITERATIONS" in
  if iterations < 1 || iterations > 10_000_000 then invalid_arg "iterations";
  let input = List.assoc name fixtures in
  let run = match variant with
    | "baseline" -> (fun () -> ignore (Sys.opaque_identity
        (Parser_baseline.parse_framed ~host:"127.0.0.1:8080" ~allow_default_host:false ~max_body_bytes:65536 input)))
    | "candidate" -> (fun () -> ignore (Sys.opaque_identity
        (Current.parse_framed ~host:"127.0.0.1:8080" ~allow_default_host:false ~max_body_bytes:65536 input)))
    | _ -> invalid_arg "variant" in
  for _ = 1 to 10_000 do run () done;
  Gc.full_major ();
  let bytes = Gc.allocated_bytes () and started = Sys.time () in
  for _ = 1 to iterations do run () done;
  let cpu = Sys.time () -. started and bytes = Gc.allocated_bytes () -. bytes in
  Printf.printf "{\"variant\":\"%s\",\"case\":\"%s\",\"iterations\":%d,\"cpu_ns\":%.3f,\"managed_bytes\":%.3f}\n%!"
    variant name iterations (cpu *. 1e9 /. float iterations) (bytes /. float iterations)
