(* Compiled by run.py with historical and current parser sources side by side. *)
let opening =
  "--example\r\nContent-Disposition: form-data; name=\"_token\"\r\n\r\ntoken\r\n--example\r\n" ^
  "Content-Disposition: form-data; name=\"document\"; filename=\"sample.txt\"\r\n" ^
  "Content-Type: text/plain\r\n\r\n"

let media = "multipart/form-data; boundary=example"
let buffered_policy = Option.get (Baseline.policy ~field:"document" ~format:Utf8_text ~max_bytes:65536)
let streaming_policy = Option.get (Streaming.policy ~field:"document" ~format:Utf8_text ~max_bytes:65536)

let compare file_size =
  let expected = String.make file_size 'a' in
  let body = opening ^ expected ^ "\r\n--example--\r\n" in
  let chunk_bytes = 4096 in
  let chunks = List.init ((String.length body + chunk_bytes - 1) / chunk_bytes) (fun i ->
    let offset = i * chunk_bytes in
    String.sub body offset (min chunk_bytes (String.length body - offset))) in
  let buffered () =
    let body = match chunks with
      | [single] -> single
      | _ ->
          let buf = Buffer.create chunk_bytes in
          List.iter (Buffer.add_string buf) chunks;
          Buffer.contents buf in
    let token, file = Result.get_ok (Baseline.decode buffered_policy ~content_type:media body) in
    token, Baseline.content file in
  let streaming () =
    let parser = Streaming.Stream.create streaming_policy ~content_type:media in
    List.iter (Streaming.Stream.feed parser) chunks;
    let token, file = Result.get_ok (Streaming.Stream.finish parser) in
    token, Streaming.content file in
  let measure trial name parse =
    let token, contents = parse () in
    if token <> "token" || contents <> expected then failwith "incorrect decoded upload";
    Gc.full_major ();
    let iterations = 300 in
    let start = Sys.time () and allocated = Gc.allocated_bytes () in
    for _ = 1 to iterations do ignore (Sys.opaque_identity (parse ())) done;
    let cpu = Sys.time () -. start and bytes = Gc.allocated_bytes () -. allocated in
    Printf.printf "%d,%d,%s,%d,%.2f,%.0f\n%!" file_size trial name iterations
      (cpu *. 1e6 /. float iterations) (bytes /. float iterations) in
  for trial = 1 to 3 do
    if trial mod 2 = 1 then (measure trial "buffered" buffered; measure trial "streaming" streaming)
    else (measure trial "streaming" streaming; measure trial "buffered" buffered)
  done

let () =
  print_endline "file_bytes,trial,parser,iterations,cpu_us_per_request,allocated_bytes_per_request";
  List.iter compare [1024; 32768; 60000]
