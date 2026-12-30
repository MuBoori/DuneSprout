module Current = Framework_http_internal.Request_head
type framing = Empty | Fixed of int | Chunked
let current input =
  Current.parse_framed ~host:"127.0.0.1:8080" ~allow_default_host:false ~max_body_bytes:64 input
  |> Result.map (fun (meth,target,fields,frame) -> meth,target,fields,
    match frame with Current.No_body -> Empty | Fixed n -> Fixed n | Chunked -> Chunked)
let baseline input =
  Parser_baseline.parse_framed ~host:"127.0.0.1:8080" ~allow_default_host:false ~max_body_bytes:64 input
  |> Result.map (fun (meth,target,fields,frame) -> meth,target,fields,
    match frame with Parser_baseline.No_body -> Empty | Fixed n -> Fixed n | Chunked -> Chunked)
let project result = Result.map (fun (request,fields) ->
  Cohttp.Request.meth request, Cohttp.Request.resource request,
  Cohttp.Request.version request, Cohttp.Header.to_list (Cohttp.Request.headers request), fields) result

let check () =
  let count = ref 0 in
  let compare input =
    incr count;
    if current input <> baseline input ||
       project (Current.parse input) <> project (Parser_baseline.parse input)
    then failwith (Printf.sprintf "parser differs from frozen baseline at case %d" !count) in
  let request = "GET /api/text/63 HTTP/1.1" and host = "Host: 127.0.0.1:8080" in
  let lines = [request; "HEAD / HTTP/1.0"; "custom / HTTP/1.1"; "OPTIONS * HTTP/1.1";
    host; "Accept: */*"; "CONTENT-LENGTH:\t00064\t"; "Transfer-Encoding: chunked";
    "Cookie: a=b"; "X-Unknown:  value \t"; "X:"; "Expect: continue"] in
  List.iter (fun source ->
    for index = 0 to String.length source do
      for byte = 0 to 255 do
        let value = String.sub source 0 index ^ String.make 1 (Char.chr byte) ^
          String.sub source index (String.length source-index) in
        compare [value;host];
        compare [request;host;value]
      done
    done) lines;
  let random = Random.State.make [| 0x47; 0x23 |] in
  for _ = 1 to 20000 do
    let arbitrary () = String.init (Random.State.int random 70)
      (fun _ -> Char.chr (Random.State.int random 256)) in
    let extra = List.init (Random.State.int random 5) (fun _ -> arbitrary ()) in
    compare ((if Random.State.bool random then request else arbitrary ()) :: host :: extra)
  done;
  List.iter (fun method_ ->
    List.iter (fun version ->
      compare [method_ ^ " / " ^ version;host];
      compare [method_ ^ " / " ^ version;"Expect: continue";host;"bad field"])
      ["HTTP/1.1";"HTTP/1.0";"HTTP/2.0";"HTTP/9.9";"HTTP/11.1";"HTTP/1.1 ";""])
    ["GET";"HEAD";"POST";"PUT";"DELETE";"OPTIONS";"TRACE";"CONNECT";"PATCH";"get";"CUSTOM";""];
  Printf.printf "Frozen parser agrees across %d generated cases\n%!" !count

let allocation () =
  let input = ["GET /api/text/63 HTTP/1.1";"Host: 127.0.0.1:8080";"Accept: */*";
    "User-Agent: matched-framework-benchmark/1"] in
  let bytes fn =
    for _ = 1 to 1000 do ignore (Sys.opaque_identity (fn input)) done;
    Gc.full_major ();
    let start = Gc.allocated_bytes () in
    for _ = 1 to 10000 do ignore (Sys.opaque_identity (fn input)) done;
    (Gc.allocated_bytes () -. start) /. 10000. in
  let before = bytes baseline and after = bytes current in
  Printf.printf "Allocation gate: baseline %.1f -> candidate %.1f bytes/head\n%!" before after;
  if after >= before *. 0.9 then failwith "parser allocation has not improved by 10%"

let () =
  if Array.to_list Sys.argv = [Sys.argv.(0);"--allocation"] then allocation () else check ()
