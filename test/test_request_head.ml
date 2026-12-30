open Framework_http_internal

let good lines = match Request_head.parse lines with
  | Ok (request, _) -> request | Error _ -> Alcotest.fail "valid request head rejected"
let bad lines = Alcotest.(check bool) "invalid head rejected" true
    (Request_head.parse lines = Error `Bad_request)

let fields () =
  (match Request_head.parse ["POST / HTTP/1.1"; "Origin: a"; "Cookie:  first ";
                             "ORIGIN:\t b\t"; "Cookie: second"] with
   | Ok (_, fields) -> Alcotest.(check (list (pair string string))) "ordered occurrences"
       ["origin", "a"; "cookie", "first"; "origin", "b"; "cookie", "second"] fields
   | Error _ -> Alcotest.fail "ordered fields rejected");
  let request = good ["GET /health HTTP/1.1"; "Host: localhost"; "X-Empty:"; "X-Spaces: \t "; "X-Value: \t a b \t"] in
  Alcotest.(check string) "method" "GET" (Cohttp.Code.string_of_method (Cohttp.Request.meth request));
  let headers = Cohttp.Request.headers request in
  List.iter (fun name -> Alcotest.(check (option string)) name (Some "") (Cohttp.Header.get headers name)) ["x-empty"; "x-spaces"];
  Alcotest.(check (option string)) "trim OWS only" (Some "a b") (Cohttp.Header.get headers "x-value");
  let duplicate = good ["POST / HTTP/1.1"; "Content-Length: 0"; "Content-Length: 1"] in
  Alcotest.(check int) "framing duplicates preserved" 2 (List.length (Cohttp.Header.get_multi (Cohttp.Request.headers duplicate) "content-length"))

let syntax () =
  List.iter (fun header -> bad ["GET / HTTP/1.1"; header])
    ["MissingColon"; ":value"; "Bad Name: value"; "Host : a"; "\tFold: a";
     "X: a\000b"; "X: a\127b"; "X: a\011b"; "X: a\012b"; "X: a\r\nb"];
  List.iter (fun request -> bad [request])
    [""; "GET  / HTTP/1.1"; "GET / HTTP/1.1 extra"; "GE(T / HTTP/1.1";
     "GET /\000 HTTP/1.1"; "GET\t/ HTTP/1.1"; "GET / HTTP/not-a-version"];
  bad [];
  Alcotest.(check bool) "unsupported HTTP version" true
    (Request_head.parse ["GET / HTTP/1.0"] = Error `Unsupported_version)

let () = Alcotest.run "request head" ["parser", [
  Alcotest.test_case "empty fields and bounded trimming" `Quick fields;
  Alcotest.test_case "strict syntax and controls" `Quick syntax
]]
