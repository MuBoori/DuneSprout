let common = [
  "Host: 127.0.0.1:8080";
  "User-Agent: Local fixture";
  "Accept: application/json";
  "Accept-Language: en-US,en;q=0.9";
  "Connection: close";
  "Cookie: owner=synthetic";
]

let fixtures = [|
  "GET /health HTTP/1.1" :: common;
  "HEAD /notices?limit=3 HTTP/1.1" :: common;
  "POST /session HTTP/1.1" :: common @ [
    "Origin: http://127.0.0.1:8080";
    "Content-Type: application/x-www-form-urlencoded";
    "Content-Length: 64"];
  "POST /upload HTTP/1.1" :: common @ ["Transfer-Encoding: ChUnKeD"];
|]

let measure label run =
  let rounds = 300_000 in
  Gc.compact ();
  let words () =
    let stat = Gc.quick_stat () in
    stat.minor_words +. stat.major_words -. stat.promoted_words in
  let before = words () in
  let started = Sys.time () in
  for i = 0 to rounds - 1 do
    ignore (Sys.opaque_identity (run fixtures.(i mod Array.length fixtures)))
  done;
  let elapsed = Sys.time () -. started in
  let allocated = words () -. before in
  Printf.printf "%s %.2f words/head %.1f ns CPU/head\n%!" label
    (allocated /. float rounds) (elapsed *. 1e9 /. float rounds)

let legacy = Legacy_head.framed ~port:8080 ~max_body_bytes:65536

let candidate ~port ~max_body_bytes lines =
  let host = "127.0.0.1:" ^ string_of_int port in
  let allow_default_host = port = 80 in
  match Framework_http_internal.Request_head.parse_framed ~host ~allow_default_host ~max_body_bytes lines with
  | Error reason -> Error reason
  | Ok (meth, target, fields, framing) ->
      let framing = match framing with
        | No_body -> Legacy_head.No_body | Fixed size -> Fixed size | Chunked -> Chunked in
      Ok (meth, target, fields, framing)

let check () =
  let count = ref 0 in
  let compare ~port ~max_body_bytes lines =
    incr count;
    if Legacy_head.framed ~port ~max_body_bytes lines <> candidate ~port ~max_body_bytes lines
    then failwith (Printf.sprintf "request framing differs from baseline at case %d" !count) in
  let compare = compare ~max_body_bytes:64 in
  Array.iter (compare ~port:8080) fixtures;
  let hosts = [ []; ["Host: 127.0.0.1:8080"]; ["HOST: 127.0.0.1:80"];
    ["Host:\t127.0.0.1 "]; ["Host:"]; ["Host: localhost:8080"];
    ["host: 127.0.0.1:8080"; "HOST: 127.0.0.1:8080"] ] in
  let lengths = [ []; ["Content-Length:"]; ["Content-Length: 0"];
    ["CONTENT-LENGTH: 00064"]; ["Content-Length: 65"]; ["Content-Length: -1"];
    ["Content-Length: 0x20"]; ["Content-Length: 10, 10"]; ["Content-Length: 10_0"];
    ["Content-Length: 1000000000000000000000000000000"];
    ["Content-Length: 0"; "Content-Length: 0"] ] in
  let transfers = [ []; ["Transfer-Encoding:\tChUnKeD "]; ["Transfer-Encoding: chunked, chunked"];
    ["Transfer-Encoding:"]; ["Transfer-Encoding: chunked"; "transfer-encoding: chunked"] ] in
  let tails = [ []; ["Expect:"]; ["EXPECT: 100-continue"]; ["Expect: foo"; "Expect: bar"];
    ["Expect: continue"; "Malformed header"]; ["X: one"; "x: two"] ] in
  let requests = ["POST / HTTP/1.1"; "CONNECT 127.0.0.1:8080 HTTP/1.1"; "custom /a HTTP/1.1";
    "HEAD / HTTP/1.0"; "GET / HTTP/2.0"; "GET / HTTP/1.1 extra"; "GET  / HTTP/1.1"; ""] in
  List.iter (fun port ->
    compare ~port [];
    List.iter (fun request ->
      List.iter (fun host ->
        List.iter (fun length ->
          List.iter (fun transfer ->
            List.iter (fun tail ->
              compare ~port (request :: host @ length @ transfer @ tail);
              compare ~port (request :: tail @ transfer @ length @ host)) tails) transfers) lengths) hosts) requests)
    [80; 8080];
  for byte = 0 to 255 do
    let c = String.make 1 (Char.chr byte) in
    let compare lines = compare ~port:8080 (lines @ ["Host: 127.0.0.1:8080"]) in
    compare ["GET / HTTP/1.1"; "X" ^ c ^ "Z: value"];
    compare ["GET / HTTP/1.1"; "X: a" ^ c ^ "b"];
    compare ["X" ^ c ^ "Z / HTTP/1.1"];
    compare ["GET /a" ^ c ^ "b HTTP/1.1"]
  done;
  Printf.printf "Request framing matches baseline across %d cases\n" !count

let () =
  if Array.to_list Sys.argv = [Sys.argv.(0); "--bench"] then (
    let run lines =
      Framework_http_internal.Request_head.parse_framed ~host:"127.0.0.1:8080"
        ~allow_default_host:false ~max_body_bytes:65536 lines in
    for i = 1 to 5 do
      if i mod 2 = 0 then (measure "candidate" run; measure "legacy" legacy)
      else (measure "legacy" legacy; measure "candidate" run)
    done)
  else check ()
