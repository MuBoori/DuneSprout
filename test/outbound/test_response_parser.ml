module P = Framework_outbound_internal.Response_parser

let limits = P.{ max_head = 512; max_headers = 8; max_body = 64 }

let source_of ?(step = max_int) text =
  let pos = ref 0 in
  fun buf off len ->
    let n = min (min len step) (String.length text - !pos) in
    Bytes.blit_string text !pos buf off n; pos := !pos + n; n

let outcome ?(limits = limits) ?(head_request = false) ?step text =
  match P.read limits ~head_request (source_of ?step text) with
  | Error P.Malformed -> "malformed" | Error P.Too_large -> "too_large" | Error P.Truncated -> "truncated"
  | Ok (r, pending) ->
      (match P.finish pending with
       | `Extra -> "malformed"
       | `End -> Printf.sprintf "%d:%s" r.status r.body)

let ok = "HTTP/1.1 200 OK\r\n"
let chunked = ok ^ "Transfer-Encoding: chunked\r\n\r\n"

(* The plan's vectors (S7). *)
let cases = [
  "length", "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok", "200:ok";
  "chunked", "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n2\r\nok\r\n1;ext=1\r\n!\r\n0\r\nX-T: 1\r\n\r\n", "200:ok!";
  "continue ignored", "HTTP/1.1 100 Continue\r\n\r\nHTTP/1.1 204 No Content\r\n\r\n", "204:";
  "cl and te", "HTTP/1.1 200 OK\r\nContent-Length: 2\r\nTransfer-Encoding: chunked\r\n\r\n2\r\nok\r\n0\r\n\r\n", "malformed";
  "two equal cl", "HTTP/1.1 200 OK\r\nContent-Length: 2\r\nContent-Length: 2\r\n\r\nok", "malformed";
  "cl list", "HTTP/1.1 200 OK\r\nContent-Length: 2, 2\r\n\r\nok", "malformed";
  "gzip chunked", "HTTP/1.1 200 OK\r\nTransfer-Encoding: gzip, chunked\r\n\r\n0\r\n\r\n", "malformed";
  "two te fields", "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\nTransfer-Encoding: chunked\r\n\r\n0\r\n\r\n", "malformed";
  "close delimited", "HTTP/1.1 200 OK\r\n\r\nok", "malformed";
  "switching", "HTTP/1.1 101 Switching Protocols\r\n\r\n", "malformed";
  "bare lf", "HTTP/1.1 200 OK\nContent-Length: 0\r\n\r\n", "malformed";
  "obs fold", "HTTP/1.1 200 OK\r\nX-A: 1\r\n continued\r\nContent-Length: 0\r\n\r\n", "malformed";
  "http/1.0", "HTTP/1.0 200 OK\r\nContent-Length: 0\r\n\r\n", "malformed";
  "chunk overflow", "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n1000000000000000\r\n", "malformed";
  "bad chunk hex", "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\nzz\r\n", "malformed";
  "chunk without crlf", "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n2\r\nokXX0\r\n\r\n", "malformed";
  "trailing bytes", "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nokEXTRA", "malformed";
  "body too large", "HTTP/1.1 200 OK\r\nContent-Length: 65\r\n\r\n", "too_large";
  "chunked too large", "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n41\r\n", "too_large";
  "too many headers", "HTTP/1.1 200 OK\r\n" ^ String.concat "" (List.init 9 (Printf.sprintf "X-%d: v\r\n")) ^ "Content-Length: 0\r\n\r\n", "too_large";
  "head too large", "HTTP/1.1 200 OK\r\nX: " ^ String.make 600 'a' ^ "\r\n\r\n", "too_large";
  "truncated body", "HTTP/1.1 200 OK\r\nContent-Length: 5\r\n\r\nok", "truncated";
  "empty stream", "", "truncated" ]

(* Controller additions: every ambiguous-framing class named in the task brief,
   with boundaries on both sides of each limit. *)
let extra_cases = [
  (* Content-Length strictness *)
  "cl conflicting", ok ^ "Content-Length: 2\r\nContent-Length: 3\r\n\r\nok", "malformed";
  "cl case-differing duplicate", ok ^ "Content-Length: 2\r\ncontent-length: 2\r\n\r\nok", "malformed";
  "cl signed", ok ^ "Content-Length: +2\r\n\r\nok", "malformed";
  "cl negative", ok ^ "Content-Length: -1\r\n\r\n", "malformed";
  "cl empty", ok ^ "Content-Length:\r\n\r\n", "malformed";
  "cl hex", ok ^ "Content-Length: 0x2\r\n\r\nok", "malformed";
  "cl 19 digits", ok ^ "Content-Length: 1000000000000000000\r\n\r\n", "malformed";
  "cl 18 digits", ok ^ "Content-Length: 100000000000000000\r\n\r\n", "too_large";
  "cl inner space", ok ^ "Content-Length: 1 2\r\n\r\nok", "malformed";
  "cl ows", ok ^ "Content-Length: \t2 \r\n\r\nok", "200:ok";
  "cl zero", ok ^ "Content-Length: 0\r\n\r\n", "200:";
  "cl at max body", ok ^ "Content-Length: 64\r\n\r\n" ^ String.make 64 'b', "200:" ^ String.make 64 'b';
  "cl leading zero", ok ^ "Content-Length: 02\r\n\r\nok", "200:ok";
  "close delimited empty", ok ^ "\r\n", "malformed";
  "cl and te reversed", ok ^ "Transfer-Encoding: chunked\r\nContent-Length: 2\r\n\r\n0\r\n\r\n", "malformed";
  (* Transfer-Encoding strictness *)
  "te identity", ok ^ "Transfer-Encoding: identity\r\n\r\n", "malformed";
  "te gzip", ok ^ "Transfer-Encoding: gzip\r\n\r\n", "malformed";
  "te chunked gzip", ok ^ "Transfer-Encoding: chunked, gzip\r\n\r\n0\r\n\r\n", "malformed";
  "te chunked twice in list", ok ^ "Transfer-Encoding: chunked, chunked\r\n\r\n0\r\n\r\n", "malformed";
  "te empty", ok ^ "Transfer-Encoding:\r\n\r\n", "malformed";
  "te with param", ok ^ "Transfer-Encoding: chunked;q=1\r\n\r\n0\r\n\r\n", "malformed";
  "te uppercase", ok ^ "Transfer-Encoding: CHUNKED\r\n\r\n2\r\nok\r\n0\r\n\r\n", "200:ok";
  "te ows", ok ^ "Transfer-Encoding:  chunked\t\r\n\r\n2\r\nok\r\n0\r\n\r\n", "200:ok";
  (* bodiless statuses *)
  "204 with cl", "HTTP/1.1 204 No Content\r\nContent-Length: 0\r\n\r\n", "malformed";
  "204 with te", "HTTP/1.1 204 No Content\r\nTransfer-Encoding: chunked\r\n\r\n", "malformed";
  "304 with cl", "HTTP/1.1 304 Not Modified\r\nContent-Length: 10\r\n\r\n", "304:";
  "304 bare", "HTTP/1.1 304 Not Modified\r\n\r\n", "304:";
  "204 then bytes", "HTTP/1.1 204 No Content\r\n\r\nX", "malformed";
  (* 1xx handling: only 100 is skipped, and it may carry no framing *)
  "102", "HTTP/1.1 102 Processing\r\n\r\nHTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n", "malformed";
  "103", "HTTP/1.1 103 Early Hints\r\nLink: </a>\r\n\r\nHTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n", "malformed";
  "100 then 101", "HTTP/1.1 100 Continue\r\n\r\nHTTP/1.1 101 Switching Protocols\r\n\r\n", "malformed";
  "100 with cl", "HTTP/1.1 100 Continue\r\nContent-Length: 0\r\n\r\nHTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n", "malformed";
  "100 with te", "HTTP/1.1 100 Continue\r\nTransfer-Encoding: chunked\r\n\r\nHTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n", "malformed";
  "100 only", "HTTP/1.1 100 Continue\r\n\r\n", "truncated";
  "four 100s", String.concat "" (List.init 4 (fun _ -> "HTTP/1.1 100 Continue\r\n\r\n")) ^ ok ^ "Content-Length: 0\r\n\r\n", "200:";
  "five 100s", String.concat "" (List.init 5 (fun _ -> "HTTP/1.1 100 Continue\r\n\r\n")) ^ ok ^ "Content-Length: 0\r\n\r\n", "malformed";
  "100 with header", "HTTP/1.1 100 Continue\r\nX-A: 1\r\n\r\n" ^ ok ^ "Content-Length: 1\r\n\r\n!", "200:!";
  (* status line *)
  "lowercase version", "http/1.1 200 OK\r\nContent-Length: 0\r\n\r\n", "malformed";
  "http/2", "HTTP/2 200 OK\r\nContent-Length: 0\r\n\r\n", "malformed";
  "http/1.2", "HTTP/1.2 200 OK\r\nContent-Length: 0\r\n\r\n", "malformed";
  "no reason sp", "HTTP/1.1 200\r\nContent-Length: 0\r\n\r\n", "malformed";
  "empty reason", "HTTP/1.1 200 \r\nContent-Length: 0\r\n\r\n", "200:";
  "two digit status", "HTTP/1.1 20 OK\r\nContent-Length: 0\r\n\r\n", "malformed";
  "four digit status", "HTTP/1.1 2000 OK\r\nContent-Length: 0\r\n\r\n", "malformed";
  "status 099", "HTTP/1.1 099 X\r\nContent-Length: 0\r\n\r\n", "malformed";
  "status 600", "HTTP/1.1 600 X\r\nContent-Length: 0\r\n\r\n", "malformed";
  "status 599", "HTTP/1.1 599 X\r\nContent-Length: 0\r\n\r\n", "599:";
  "double sp", "HTTP/1.1  200 OK\r\nContent-Length: 0\r\n\r\n", "malformed";
  "leading crlf", "\r\nHTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n", "malformed";
  "leading space", " HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n", "malformed";
  "nul in reason", "HTTP/1.1 200 O\000K\r\nContent-Length: 0\r\n\r\n", "malformed";
  "ctl in reason", "HTTP/1.1 200 O\001K\r\nContent-Length: 0\r\n\r\n", "malformed";
  "del in reason", "HTTP/1.1 200 O\127K\r\nContent-Length: 0\r\n\r\n", "malformed";
  (* field syntax: bare CR/LF, NUL, obs-fold, whitespace before colon *)
  "bare cr in value", ok ^ "X-A: 1\r2\r\nContent-Length: 0\r\n\r\n", "malformed";
  "bare cr line end", ok ^ "X-A: 1\rContent-Length: 0\r\n\r\n", "malformed";
  "bare lf in head", ok ^ "X-A: 1\nContent-Length: 0\r\n\r\n", "malformed";
  "bare lf terminator", ok ^ "Content-Length: 0\r\n\n", "malformed";
  "cr cr lf", ok ^ "Content-Length: 0\r\r\n\r\n", "malformed";
  "nul in value", ok ^ "X-A: a\000b\r\nContent-Length: 0\r\n\r\n", "malformed";
  "nul in name", ok ^ "X\000A: 1\r\nContent-Length: 0\r\n\r\n", "malformed";
  "ctl in value", ok ^ "X-A: a\027b\r\nContent-Length: 0\r\n\r\n", "malformed";
  "obs fold tab", ok ^ "X-A: 1\r\n\tcontinued\r\nContent-Length: 0\r\n\r\n", "malformed";
  "obs fold with colon", ok ^ "X-A: 1\r\n Content-Length: 5\r\nContent-Length: 0\r\n\r\n", "malformed";
  "space before colon", ok ^ "Content-Length : 2\r\n\r\nok", "malformed";
  "tab before colon", ok ^ "Content-Length\t: 2\r\n\r\nok", "malformed";
  "no colon", ok ^ "X-A\r\nContent-Length: 0\r\n\r\n", "malformed";
  "empty name", ok ^ ": v\r\nContent-Length: 0\r\n\r\n", "malformed";
  "space in name", ok ^ "X A: v\r\nContent-Length: 0\r\n\r\n", "malformed";
  "high bytes in value", ok ^ "X-A: caf\xc3\xa9\r\nContent-Length: 0\r\n\r\n", "200:";
  "tab in value", ok ^ "X-A: a\tb\r\nContent-Length: 0\r\n\r\n", "200:";
  (* head bounds: max_head 512 counts every head byte including CRLFs *)
  "head exactly at limit", ok ^ "X: " ^ String.make (512 - 43) 'a' ^ "\r\nContent-Length: 0\r\n\r\n", "200:";
  "head one over limit", ok ^ "X: " ^ String.make (512 - 42) 'a' ^ "\r\nContent-Length: 0\r\n\r\n", "too_large";
  "nine headers", ok ^ String.concat "" (List.init 8 (Printf.sprintf "X-%d: v\r\n")) ^ "Content-Length: 0\r\n\r\n", "too_large";
  "eight headers", ok ^ String.concat "" (List.init 7 (Printf.sprintf "X-%d: v\r\n")) ^ "Content-Length: 0\r\n\r\n", "200:";
  "long status line", "HTTP/1.1 200 " ^ String.make 600 'r' ^ "\r\nContent-Length: 0\r\n\r\n", "too_large";
  "head truncated", ok ^ "Content-Length: 0\r\n", "truncated";
  "head truncated mid cr", ok ^ "Content-Length: 0\r\n\r", "truncated";
  (* chunked framing *)
  "chunk size 15 digits too large", chunked ^ "000000000000041\r\n", "too_large";
  "chunk size 15 digits ok", chunked ^ "000000000000002\r\nok\r\n0\r\n\r\n", "200:ok";
  "chunk size 16 zeros", chunked ^ "0000000000000000\r\n\r\n", "malformed";
  "chunk size empty", chunked ^ "\r\nok\r\n0\r\n\r\n", "malformed";
  "chunk size empty as the last chunk", chunked ^ "\r\n\r\n", "malformed";
  "chunk size signed", chunked ^ "+2\r\nok\r\n0\r\n\r\n", "malformed";
  "chunk size 0x", chunked ^ "0x2\r\nok\r\n0\r\n\r\n", "malformed";
  "chunk size trailing space", chunked ^ "2 \r\nok\r\n0\r\n\r\n", "malformed";
  "chunk size leading space", chunked ^ " 2\r\nok\r\n0\r\n\r\n", "malformed";
  "chunk size bare lf", chunked ^ "2\nok\r\n0\r\n\r\n", "malformed";
  "chunk size nul", chunked ^ "2\000\r\nok\r\n0\r\n\r\n", "malformed";
  "chunk size upper hex", chunked ^ "A\r\n0123456789\r\n0\r\n\r\n", "200:0123456789";
  "chunk data bare lf", chunked ^ "2\r\nok\n0\r\n\r\n", "malformed";
  "chunk data cr only", chunked ^ "2\r\nok\r0\r\n\r\n", "malformed";
  "chunk data overrun", chunked ^ "2\r\nokk\r\n0\r\n\r\n", "malformed";
  "chunk data truncated", chunked ^ "5\r\nok", "truncated";
  "chunk crlf truncated", chunked ^ "2\r\nok\r", "truncated";
  "chunk sum at max body", chunked ^ "20\r\n" ^ String.make 32 'c' ^ "\r\n20\r\n" ^ String.make 32 'd' ^ "\r\n0\r\n\r\n",
    "200:" ^ String.make 32 'c' ^ String.make 32 'd';
  "chunk sum over max body", chunked ^ "20\r\n" ^ String.make 32 'c' ^ "\r\n21\r\n" ^ String.make 33 'd' ^ "\r\n0\r\n\r\n",
    "too_large";
  (* chunk extensions: ;name[=token|quoted-string], no whitespace, no controls *)
  "ext token", chunked ^ "2;a=b\r\nok\r\n0;last\r\n\r\n", "200:ok";
  "ext quoted", chunked ^ "2;a=\"b c\"\r\nok\r\n0\r\n\r\n", "200:ok";
  "ext quoted escape", chunked ^ "2;a=\"b\\\"c\"\r\nok\r\n0\r\n\r\n", "200:ok";
  "ext several", chunked ^ "2;a=1;b;c=\"x\"\r\nok\r\n0\r\n\r\n", "200:ok";
  "ext empty", chunked ^ "2;\r\nok\r\n0\r\n\r\n", "malformed";
  "ext empty name", chunked ^ "2;=1\r\nok\r\n0\r\n\r\n", "malformed";
  "ext empty value", chunked ^ "2;a=\r\nok\r\n0\r\n\r\n", "malformed";
  "ext nul", chunked ^ "2;a\000\r\nok\r\n0\r\n\r\n", "malformed";
  "ext ctl", chunked ^ "2;a=\001\r\nok\r\n0\r\n\r\n", "malformed";
  "ext space", chunked ^ "2; a=1\r\nok\r\n0\r\n\r\n", "malformed";
  "ext unterminated quote", chunked ^ "2;a=\"b\r\nok\r\n0\r\n\r\n", "malformed";
  "ext text after quote", chunked ^ "2;a=\"b\"c\r\nok\r\n0\r\n\r\n", "malformed";
  "ext quoted pair nul", chunked ^ "2;a=\"\\\000\"\r\nok\r\n0\r\n\r\n", "malformed";
  "ext quoted pair ctl", chunked ^ "2;a=\"\\\001\"\r\nok\r\n0\r\n\r\n", "malformed";
  "ext nul in quote", chunked ^ "2;a=\"b\000\"\r\nok\r\n0\r\n\r\n", "malformed";
  "ext separator in name", chunked ^ "2;a/b=1\r\nok\r\n0\r\n\r\n", "malformed";
  "ext double semicolon", chunked ^ "2;;a\r\nok\r\n0\r\n\r\n", "malformed";
  "ext on last chunk bad", chunked ^ "2\r\nok\r\n0;\000\r\n\r\n", "malformed";
  "chunk line too long", chunked ^ "2;a=" ^ String.make 1100 'x' ^ "\r\nok\r\n0\r\n\r\n", "too_large";
  (* trailers and the final CRLF *)
  "trailer ok", chunked ^ "0\r\nX-T: 1\r\nX-U: 2\r\n\r\n", "200:";
  "trailer bad syntax", chunked ^ "0\r\nX-T 1\r\n\r\n", "malformed";
  "trailer nul", chunked ^ "0\r\nX-T: \000\r\n\r\n", "malformed";
  "trailer obs fold", chunked ^ "0\r\nX-T: 1\r\n 2\r\n\r\n", "malformed";
  "trailer bare lf", chunked ^ "0\r\nX-T: 1\n\r\n", "malformed";
  "trailers at max count", chunked ^ "0\r\n" ^ String.concat "" (List.init 8 (Printf.sprintf "T-%d: v\r\n")) ^ "\r\n", "200:";
  "trailers over max count", chunked ^ "0\r\n" ^ String.concat "" (List.init 9 (Printf.sprintf "T-%d: v\r\n")) ^ "\r\n", "too_large";
  "trailer over max head", chunked ^ "0\r\nT: " ^ String.make 600 't' ^ "\r\n\r\n", "too_large";
  "missing final crlf", chunked ^ "0\r\n", "truncated";
  "final cr only", chunked ^ "0\r\n\r", "truncated";
  "final bare lf", chunked ^ "0\r\n\n", "malformed";
  "bytes after last chunk", chunked ^ "0\r\n\r\nX", "malformed";
  "bytes after last chunk long", chunked ^ "2\r\nok\r\n0\r\n\r\nHTTP/1.1 200 OK\r\n\r\n", "malformed";
  "pipelined response", ok ^ "Content-Length: 0\r\n\r\n" ^ ok ^ "Content-Length: 0\r\n\r\n", "malformed";
  (* HEAD responses: framing headers are validated but no body is read *)
]

let head_cases = [
  "head with cl", ok ^ "Content-Length: 10\r\n\r\n", "200:";
  "head with chunked", ok ^ "Transfer-Encoding: chunked\r\n\r\n", "200:";
  "head without framing", ok ^ "\r\n", "200:";
  "head with cl and te", ok ^ "Content-Length: 10\r\nTransfer-Encoding: chunked\r\n\r\n", "malformed";
  "head with two cl", ok ^ "Content-Length: 1\r\nContent-Length: 1\r\n\r\n", "malformed";
  "head with gzip te", ok ^ "Transfer-Encoding: gzip\r\n\r\n", "malformed";
  "head with body bytes", ok ^ "Content-Length: 2\r\n\r\nok", "malformed";
]

let check_all ?head_request list =
  List.iter (fun (name, text, expected) ->
    Alcotest.(check string) name expected (outcome ?head_request text);
    Alcotest.(check string) (name ^ " bytewise") expected (outcome ?head_request ~step:1 text);
    Alcotest.(check string) (name ^ " 7-byte reads") expected (outcome ?head_request ~step:7 text)) list

let framing () =
  check_all cases;
  Alcotest.(check string) "head request" "200:" (outcome ~head_request:true "HTTP/1.1 200 OK\r\nContent-Length: 10\r\n\r\n")

let strict () = check_all extra_cases; check_all ~head_request:true head_cases

(* The outcome must not depend on how the peer splits its bytes. At a line
   budget boundary a CR followed by something other than LF must give the
   same error whether or not the next byte has already arrived. *)
let split_independence () =
  let tight = P.{ max_head = 20; max_headers = 8; max_body = 64 } in
  List.iter (fun (name, text, expected) ->
    List.iter (fun step ->
      Alcotest.(check string) (Printf.sprintf "%s step %d" name step) expected (outcome ~limits:tight ~step text))
      [1; 2; 3; 7; max_int])
    [ "cr at budget then junk", ok ^ "XY\rZ\r\n\r\n", "too_large";
      "cr at budget then lf", ok ^ "XY\r\n\r\n", "too_large";
      "lf at budget", ok ^ "XY\n\r\n", "too_large";
      "cr inside budget then junk", ok ^ "X\rZ\r\n\r\n", "malformed";
      "lf inside budget", ok ^ "X\n\r\n", "malformed" ];
  (* the CRLF after chunk data: anything but CRLF is malformed, early end is truncated *)
  List.iter (fun (name, text, expected) ->
    List.iter (fun step ->
      Alcotest.(check string) (Printf.sprintf "%s step %d" name step) expected (outcome ~step text)) [1; 2; 3; max_int])
    [ "data then x", chunked ^ "2\r\nokx", "malformed";
      "data then cr x", chunked ^ "2\r\nok\rx", "malformed";
      "data then lf", chunked ^ "2\r\nok\n", "malformed";
      "data then end", chunked ^ "2\r\nok", "truncated" ]

(* The chunk-size line has its own 1024-byte budget, independent of the
   (larger) head buffer. *)
let chunk_line_budget () =
  let large = P.{ max_head = 4096; max_headers = 8; max_body = 64 } in
  List.iter (fun step ->
    Alcotest.(check string) "chunk line over 1024 bytes" "too_large"
      (outcome ~limits:large ~step (chunked ^ "2;a=" ^ String.make 1100 'x' ^ "\r\nok\r\n0\r\n\r\n"));
    Alcotest.(check string) "chunk line of 1024 bytes" "200:ok"
      (outcome ~limits:large ~step (chunked ^ "2;a=" ^ String.make (1024 - 6) 'x' ^ "\r\nok\r\n0\r\n\r\n")))
    [1; 7; max_int]

let headers () =
  match P.read limits ~head_request:false (source_of (ok ^ "X-A: \t a b \t\r\nContent-Length: 0\r\n\r\n")) with
  | Ok (r, _) -> Alcotest.(check (list (pair string string))) "lowercased names, OWS trimmed"
                   ["x-a", "a b"; "content-length", "0"] r.P.headers
  | Error _ -> Alcotest.fail "expected a response"

(* A source that raises propagates the exception (Eio cancellation and
   timeouts must never be swallowed). *)
exception Stop
let raising_source () =
  let text = ok ^ "Content-Length: 5\r\n\r\nok" in
  let inner = source_of text in
  let delivered = ref 0 in
  let source buf off len =
    if !delivered >= String.length text then raise Stop
    else (let n = inner buf off len in delivered := !delivered + n; n) in
  match P.read limits ~head_request:false source with
  | exception Stop -> ()
  | _ -> Alcotest.fail "source exception swallowed"

(* Fix round 1 (amendment E3). One wire budget of [max_head] bytes is shared
   by every chunk-size line (extensions included), every CRLF after chunk
   data, the last-chunk line, every trailer line and the final CRLF of a
   message. Exceeding it is Too_large, as for an oversize head. *)
let chunk_metadata_budget () =
  let roomy = P.{ max_head = 4096; max_headers = 8; max_body = 64 } in
  let one_byte_chunks ~ext n =
    chunked ^ String.concat "" (List.init n (fun _ -> "1" ^ ext ^ "\r\nX\r\n")) ^ "0\r\n\r\n" in
  let long_ext = ";a=" ^ String.make 1000 'x' in
  List.iter (fun step ->
    (* the review's amplification vector: 64 body bytes behind ~64 KiB of
       chunk extensions *)
    Alcotest.(check string) "64 one-byte chunks with 1000-byte extensions" "too_large"
      (outcome ~limits:roomy ~step (one_byte_chunks ~ext:long_ext 64));
    Alcotest.(check string) "the same with max_head 512" "too_large"
      (outcome ~step (one_byte_chunks ~ext:(";a=" ^ String.make 400 'x') 64));
    (* legitimate many-small-chunk bodies inside the budget still parse:
       64 x (3 + 2) + 3 + 2 = 325 bytes of metadata, and 453 with ";e" *)
    Alcotest.(check string) "64 one-byte chunks" ("200:" ^ String.make 64 'X')
      (outcome ~step (one_byte_chunks ~ext:"" 64));
    Alcotest.(check string) "64 one-byte chunks with short extensions" ("200:" ^ String.make 64 'X')
      (outcome ~step (one_byte_chunks ~ext:";e" 64));
    (* exact boundary (E4: max_head plus the 1 body byte received):
       line (4 + 500 + 2) + data CRLF 2 + "0\r\n" 3 + final CRLF 2 = 513 *)
    Alcotest.(check string) "metadata exactly at max_head + body" "200:X"
      (outcome ~step (chunked ^ "1;a=" ^ String.make 500 'b' ^ "\r\nX\r\n0\r\n\r\n"));
    Alcotest.(check string) "metadata one byte over max_head + body" "too_large"
      (outcome ~step (chunked ^ "1;a=" ^ String.make 501 'b' ^ "\r\nX\r\n0\r\n\r\n"));
    (* a chunk line that leaves 2 or 1 bytes before the data CRLF (after the
       1-byte data credit): the last-chunk line, or the data CRLF itself, is
       over budget, which is Too_large, not Malformed *)
    Alcotest.(check string) "last chunk with no budget left" "too_large"
      (outcome ~step (chunked ^ "1;a=" ^ String.make 505 'b' ^ "\r\nX\r\n0\r\n\r\n"));
    Alcotest.(check string) "data CRLF with one byte of budget left" "too_large"
      (outcome ~step (chunked ^ "1;a=" ^ String.make 506 'b' ^ "\r\nX\r\n0\r\n\r\n"));
    (* trailers share the budget: each line fits, their total does not *)
    Alcotest.(check string) "trailers over the shared budget" "too_large"
      (outcome ~step (chunked ^ "0\r\n" ^ String.concat "" (List.init 5 (fun i -> Printf.sprintf "T-%d: %s\r\n" i (String.make 100 't'))) ^ "\r\n"));
    Alcotest.(check string) "trailers inside the shared budget" "200:"
      (outcome ~step (chunked ^ "0\r\n" ^ String.concat "" (List.init 4 (fun i -> Printf.sprintf "T-%d: %s\r\n" i (String.make 100 't'))) ^ "\r\n"));
    Alcotest.(check string) "chunk lines and trailers share one budget" "too_large"
      (outcome ~step (chunked ^ "1;a=" ^ String.make 300 'b' ^ "\r\nX\r\n0\r\nT: " ^ String.make 200 't' ^ "\r\n\r\n")))
    [1; 7; max_int]

(* One head budget is shared by every 100 Continue head and the final head. *)
let continue_budget () =
  let continue_with n = "HTTP/1.1 100 Continue\r\nX: " ^ String.make n 'c' ^ "\r\n\r\n" in
  let final n = ok ^ "Y: " ^ String.make n 'f' ^ "\r\nContent-Length: 0\r\n\r\n" in
  List.iter (fun step ->
    Alcotest.(check string) "100 head and final head over the budget" "too_large"
      (outcome ~step (continue_with 300 ^ final 300));
    Alcotest.(check string) "four 100 heads over the budget" "too_large"
      (outcome ~step (String.concat "" (List.init 4 (fun _ -> continue_with 120)) ^ final 10));
    (* 100 head: 23 + 3 + n + 2 + 2; final: 17 + 3 + m + 2 + 19 + 2 *)
    Alcotest.(check string) "100 head and final head at the budget" "200:"
      (outcome ~step (continue_with 200 ^ final (512 - 30 - 200 - 43)));
    Alcotest.(check string) "100 head and final head one over" "too_large"
      (outcome ~step (continue_with 200 ^ final (512 - 30 - 200 - 42))))
    [1; 7; max_int]

(* [fill] refuses a source that returns a negative count or more than it was
   offered: the read is Malformed, never a loop or a corrupted buffer. *)
exception Looped
let bad_source_counts () =
  let text = ok ^ "Content-Length: 2\r\n\r\nok" in
  let negative () =
    let calls = ref 0 in
    fun _ _ _ -> incr calls; if !calls > 1000 then raise Looped else -1 in
  let over_large () =
    let inner = source_of text in
    fun buf off len -> let n = inner buf off len in if n = 0 then 0 else len + 1 in
  let first_then f =
    let inner = source_of ok and served = ref false in
    fun buf off len -> if !served then f buf off len else (served := true; inner buf off len) in
  let check name source =
    let got = match P.read limits ~head_request:false source with
      | exception Looped -> "looped" | exception e -> "raised " ^ Printexc.to_string e
      | Error P.Malformed -> "malformed" | Error P.Too_large -> "too_large" | Error P.Truncated -> "truncated"
      | Ok _ -> "ok" in
    Alcotest.(check string) name "malformed" got in
  check "negative count" (negative ());
  check "negative count after data" (first_then (negative ()));
  check "count above the offered length" (over_large ());
  check "count one above the offered length, nothing written" (fun _ _ len -> len + 1);
  check "huge count" (fun _ _ _ -> max_int);
  check "min_int count" (fun _ _ _ -> min_int);
  (* finish treats any non-zero count, including an invalid one, as extra bytes *)
  let calls = ref 0 in
  let source buf off len =
    incr calls;
    if !calls = 1 then (let s = text in Bytes.blit_string s 0 buf off (String.length s); String.length s)
    else (ignore len; -1) in
  match P.read limits ~head_request:false source with
  | Ok (_, pending) -> Alcotest.(check bool) "finish on a negative count is Extra" true (P.finish pending = `Extra)
  | Error _ -> Alcotest.fail "expected a response"

(* Property/fuzz test, no new dependencies: for random inputs (pure noise and
   mutations of valid responses) at random read sizes and limits, [read] never
   raises, an [Ok] body is never longer than [max_body], and the outcome does
   not depend on how the stream is split. Valid chunked encodings of random
   bodies round-trip and over-bound bodies are Too_large. *)
let seeds = [| 0x5eed; 0x0b4; 0x57 |]

let alphabet = "HTTP/1.1 200 OK\r\n:;=\"\\,\t0123456789abcdefABCDEF-xX\000\001\127\255Content-LengthTransfer-Encodingchunked"

let mutate rng text =
  let b = Buffer.create (String.length text + 8) in
  let n = String.length text in
  let edits = 1 + Random.State.int rng 4 in
  let positions = List.init edits (fun _ -> Random.State.int rng (n + 1)) in
  String.iteri (fun i c ->
    if List.mem i positions then
      (match Random.State.int rng 4 with
       | 0 -> ()                                                                  (* delete *)
       | 1 -> Buffer.add_char b alphabet.[Random.State.int rng (String.length alphabet)]   (* replace *)
       | 2 -> Buffer.add_char b c; Buffer.add_char b alphabet.[Random.State.int rng (String.length alphabet)]
       | _ -> Buffer.add_char b c; Buffer.add_char b c)                           (* duplicate *)
    else Buffer.add_char b c) text;
  Buffer.contents b

(* Wire bound: [read] never takes more from its source than one head budget
   (all 100 heads and the final head), the body bound, the chunk-metadata
   budget (E4: max_head + body bytes received, so at most max_head +
   max_body), and at most one buffer of read-ahead (max 1024 (max_head + 2)):
   2 * max_body + max_head for the body, plus the head and buffer terms. *)
let wire_bound limits = 2 * limits.P.max_body + limits.P.max_head + limits.P.max_head + max 1024 (limits.P.max_head + 2)

let classify limits ~head_request ~step text =
  let inner = source_of ~step text and consumed = ref 0 in
  let source buf off len = let n = inner buf off len in consumed := !consumed + n; n in
  let result = P.read limits ~head_request source in
  if !consumed > wire_bound limits then
    Alcotest.failf "read %d wire bytes, over the bound %d, for %S" !consumed (wire_bound limits) text;
  match result with
  | exception e -> Alcotest.failf "raised %s on %S" (Printexc.to_string e) text
  | Error P.Malformed -> "malformed" | Error P.Too_large -> "too_large" | Error P.Truncated -> "truncated"
  | Ok (r, pending) ->
      if String.length r.P.body > limits.P.max_body then
        Alcotest.failf "body of %d bytes over bound %d accepted for %S" (String.length r.P.body) limits.P.max_body text;
      (match P.finish pending with
       | exception e -> Alcotest.failf "finish raised %s on %S" (Printexc.to_string e) text
       | `Extra -> "malformed"
       | `End -> Printf.sprintf "%d:%s" r.P.status r.P.body)

(* A valid chunked encoding of [body] (chunks of 1..[chunk] bytes, random
   extensions up to [ext] bytes, then [trailers]) and the metadata events in
   wire order: every chunk-size line with its CRLF, each chunk's data, the
   CRLF after it, the last chunk, every trailer line and the final CRLF. *)
let encode_chunked ?(ext = 4) ?(chunk = 9) ?(trailers = []) rng body =
  let b = Buffer.create (String.length body * 2 + 32) in
  let events = ref [] in
  let emit kind text = Buffer.add_string b text; events := (kind, String.length text) :: !events in
  let rec go i =
    if i >= String.length body then begin
      emit `Chunk_line "0\r\n"; List.iter (emit `Trailer) trailers; emit `Trailer "\r\n" end
    else begin
      let k = min (String.length body - i) (1 + Random.State.int rng chunk) in
      let size = Printf.sprintf (if Random.State.bool rng then "%x" else "%X") k in
      let e = if Random.State.int rng 3 = 0 then ";e=" ^ String.make (1 + Random.State.int rng ext) 'v' else "" in
      emit `Chunk_line (size ^ e ^ "\r\n"); emit `Data (String.sub body i k); emit `Crlf "\r\n";
      go (i + k) end in
  go 0; Buffer.contents b, List.rev !events

(* E4 model: each metadata line must fit its cap (1024 for chunk-size lines,
   max_head for a trailer line) and the running metadata total must stay
   within max_head plus the body bytes received so far. *)
let fits limits events =
  let rec go used body = function
    | [] -> true
    | (kind, n) :: rest ->
        let line cap = n <= cap && used + n <= limits.P.max_head + body && go (used + n) body rest in
        match kind with
        | `Data -> go used (body + n) rest
        | `Chunk_line -> line 1024 | `Trailer -> line limits.P.max_head | `Crlf -> line max_int in
  go 0 0 events

(* Fix round 2 (amendment E4). The chunk-metadata budget is max_head plus
   the body bytes received so far, so large bodies in ordinary chunk sizes
   parse at a small max_head, while bodies split into tiny chunks with long
   extensions or trailers are still refused and the wire bytes stay within
   2 * max_body + max_head (plus the head and read-ahead terms, checked by
   [classify] on every case). *)
let kib = 1024
let large = P.{ max_head = kib; max_headers = 8; max_body = 256 * kib }

let chunks_of ?(ext = "") size body =
  let b = Buffer.create (String.length body * 2) in
  let rec go i =
    if i >= String.length body then Buffer.add_string b "0\r\n\r\n"
    else (let k = min size (String.length body - i) in
          Buffer.add_string b (Printf.sprintf "%x%s\r\n" k ext); Buffer.add_substring b body i k;
          Buffer.add_string b "\r\n"; go (i + k)) in
  go 0; chunked ^ Buffer.contents b

let large_chunked_bodies () =
  let body n = String.init n (fun i -> Char.chr (32 + i mod 95)) in
  let mib = P.{ large with max_body = 1024 * kib } in
  List.iter (fun step ->
    List.iter (fun (name, limits, size, n) ->
      Alcotest.(check bool) name true
        (classify limits ~head_request:false ~step (chunks_of size (body n)) = "200:" ^ body n))
      [ "256 KiB in 4 KiB chunks at max_head 1 KiB", large, 4 * kib, 256 * kib;
        "256 KiB in 100-byte chunks at max_head 1 KiB", large, 100, 256 * kib;
        "256 KiB in 8-byte chunks at max_head 1 KiB", large, 8, 256 * kib;
        (* 256 chunks x 8 bytes of metadata: over the E3 budget of max_head *)
        "1 MiB in 4 KiB chunks at max_head 1 KiB", mib, 4 * kib, 1024 * kib ])
    [1; 7; max_int]

(* Credit counts only body bytes already received, and a trailer line keeps
   its own max_head cap. *)
let body_credit () =
  let chunk = "40\r\n" ^ String.make 64 'b' ^ "\r\n0\r\n" in
  let trailer n = "T: " ^ String.make (n - 5) 't' ^ "\r\n" in
  List.iter (fun step ->
    (* metadata 4 + 2 + 3 + 512 + 2 = 523 > max_head, within max_head + 64 *)
    Alcotest.(check string) "trailer paid by body credit" ("200:" ^ String.make 64 'b')
      (outcome ~step (chunked ^ chunk ^ trailer 512 ^ "\r\n"));
    Alcotest.(check string) "trailer line over max_head" "too_large"
      (outcome ~step (chunked ^ chunk ^ trailer 513 ^ "\r\n"));
    (* two trailers: 4 + 2 + 3 + 300 + 265 + 2 = 576 = max_head + 64, then one byte more *)
    Alcotest.(check string) "metadata at max_head + body" ("200:" ^ String.make 64 'b')
      (outcome ~step (chunked ^ chunk ^ trailer 300 ^ trailer 265 ^ "\r\n"));
    Alcotest.(check string) "metadata over max_head + body" "too_large"
      (outcome ~step (chunked ^ chunk ^ trailer 300 ^ trailer 266 ^ "\r\n"));
    (* credit is not granted before the data arrives: a first chunk line
       longer than max_head is refused even though the chunk would pay for it *)
    Alcotest.(check string) "no credit before data" "too_large"
      (outcome ~limits:P.{ max_head = 64; max_headers = 8; max_body = 1024 } ~step
         (chunked ^ "200;a=" ^ String.make 60 'x' ^ "\r\n" ^ String.make 512 'd' ^ "\r\n0\r\n\r\n")))
    [1; 7; max_int]

let amplification_e4 () =
  let flood ?(ext = "") n = chunked ^ String.concat "" (List.init n (fun _ -> "1" ^ ext ^ "\r\nX\r\n")) ^ "0\r\n\r\n" in
  let bounded name limits text =
    let inner = source_of text and consumed = ref 0 in
    let source buf off len = let n = inner buf off len in consumed := !consumed + n; n in
    let got = match P.read limits ~head_request:false source with
      | Error P.Too_large -> "too_large" | Error _ -> "other error" | Ok _ -> "ok" in
    Alcotest.(check string) name "too_large" got;
    (* refused long before the end: within the head, about 2 * max_head of
       metadata and body, and one buffer of read-ahead *)
    let limit = String.length chunked + 3 * limits.P.max_head + max 1024 (limits.P.max_head + 2) in
    if !consumed > limit then Alcotest.failf "%s read %d wire bytes, over %d" name !consumed limit in
  let roomy = P.{ max_head = 4096; max_headers = 8; max_body = 64 } in
  bounded "review vector: 64 one-byte chunks, 1000-byte extensions" roomy (flood ~ext:(";a=" ^ String.make 1000 'x') 64);
  bounded "10000 one-byte chunks, 40-byte extensions" large (flood ~ext:(";a=" ^ String.make 40 'x') 10000);
  bounded "10000 one-byte chunks, 1000-byte extensions" large (flood ~ext:(";a=" ^ String.make 1000 'x') 10000);
  bounded "10000 one-byte chunks" large (flood 10000);
  bounded "256 KiB of 2-byte chunks" large (chunks_of 2 (String.make (256 * kib) 'y'));
  List.iter (fun step ->
    Alcotest.(check string) "flood is split independent" "too_large"
      (classify large ~head_request:false ~step (flood ~ext:";e" 10000)))
    [1; 7; max_int]

let fuzz () =
  let corpus = List.map (fun (_, text, _) -> text) (cases @ extra_cases @ head_cases) in
  let corpus = Array.of_list corpus in
  Array.iter (fun seed ->
    let rng = Random.State.make [| seed |] in
    for _ = 1 to 4000 do
      let limits = P.{ max_head = 32 + Random.State.int rng 600; max_headers = 1 + Random.State.int rng 10;
                       max_body = Random.State.int rng 100 } in
      let head_request = Random.State.int rng 8 = 0 in
      let text =
        match Random.State.int rng 3 with
        | 0 -> String.init (Random.State.int rng 200) (fun _ -> Char.chr (Random.State.int rng 256))
        | _ -> mutate rng corpus.(Random.State.int rng (Array.length corpus)) in
      let whole = classify limits ~head_request ~step:max_int text in
      let step = 1 + Random.State.int rng 13 in
      let split = classify limits ~head_request ~step text in
      if whole <> split then Alcotest.failf "split-dependent outcome (%s vs %s, step %d) for %S" whole split step text
    done;
    for _ = 1 to 1000 do
      let max_body = Random.State.int rng 200 in
      let limits = P.{ max_head = 512; max_headers = 8; max_body } in
      let size = Random.State.int rng 260 in
      let body = String.init size (fun _ -> Char.chr (Random.State.int rng 256)) in
      let step = 1 + Random.State.int rng 17 in
      let encoded, events = encode_chunked rng body in
      let expected = if size <= max_body && fits limits events then "200:" ^ body else "too_large" in
      Alcotest.(check string) "chunked round trip" expected
        (classify limits ~head_request:false ~step (chunked ^ encoded));
      let expected = if size <= max_body then "200:" ^ body else "too_large" in
      Alcotest.(check string) "length round trip" expected
        (classify limits ~head_request:false ~step (ok ^ Printf.sprintf "Content-Length: %d\r\n\r\n" size ^ body))
    done;
    (* amplification: many tiny chunks with long extensions and trailers
       never make [read] take more than the wire bound *)
    for _ = 1 to 500 do
      let limits = P.{ max_head = 256 + Random.State.int rng 2048; max_headers = 8; max_body = 1 + Random.State.int rng 256 } in
      let body = String.make (Random.State.int rng (limits.P.max_body + 1)) 'b' in
      let trailers = List.init (Random.State.int rng 8) (fun i ->
          Printf.sprintf "T-%d: %s\r\n" i (String.make (Random.State.int rng 400) 't')) in
      let encoded, events = encode_chunked ~ext:900 ~chunk:(1 + Random.State.int rng 64) ~trailers rng body in
      let step = 1 + Random.State.int rng 17 in
      let expected = if fits limits events then "200:" ^ body else "too_large" in
      Alcotest.(check string) "amplification bounded" expected
        (classify limits ~head_request:false ~step (chunked ^ encoded))
    done) seeds

let () = Alcotest.run "outbound-response"
  [ "framing (S7)", [ Alcotest.test_case "vectors" `Quick framing; Alcotest.test_case "strict vectors" `Quick strict;
                      Alcotest.test_case "split independence" `Quick split_independence;
                      Alcotest.test_case "chunk line budget" `Quick chunk_line_budget;
                      Alcotest.test_case "headers" `Quick headers;
                      Alcotest.test_case "source exception propagates" `Quick raising_source ];
    "fix round 1 (E3)", [ Alcotest.test_case "chunk metadata budget" `Quick chunk_metadata_budget;
                          Alcotest.test_case "continue head budget" `Quick continue_budget;
                          Alcotest.test_case "bad source counts" `Quick bad_source_counts ];
    "fix round 2 (E4)", [ Alcotest.test_case "large chunked bodies" `Quick large_chunked_bodies;
                          Alcotest.test_case "body credit" `Quick body_credit;
                          Alcotest.test_case "amplification" `Quick amplification_e4 ];
    "property", [ Alcotest.test_case "fuzz" `Quick fuzz ] ]
