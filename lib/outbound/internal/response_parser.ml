type limits = { max_head : int; max_headers : int; max_body : int }
type response = { status : int; headers : (string * string) list; body : string }
type error = Malformed | Too_large | Truncated
type source = bytes -> int -> int -> int
exception Fail of error

type reader = { source : source; buffer : Bytes.t; mutable start : int; mutable stop : int; mutable eof : bool }
type pending = reader

let fill r =
  if r.eof then raise (Fail Truncated);
  if r.start > 0 then begin
    Bytes.blit r.buffer r.start r.buffer 0 (r.stop - r.start);
    r.stop <- r.stop - r.start; r.start <- 0 end;
  if r.stop = Bytes.length r.buffer then raise (Fail Too_large);
  let available = Bytes.length r.buffer - r.stop in
  let n = r.source r.buffer r.stop available in
  (* A source outside its contract (a negative count, or more than it was
     offered) is Malformed: never a loop, never a corrupted buffer. *)
  if n < 0 || n > available then raise (Fail Malformed)
  else if n = 0 then (r.eof <- true; raise (Fail Truncated)) else r.stop <- r.stop + n

(* One CRLF-terminated line of at most [budget] bytes including CRLF. The
   budget is checked before each byte is examined, so the outcome never
   depends on how the peer split its bytes across reads: a byte at offset k
   with k + 2 > budget cannot start a CRLF that fits, whatever it is. *)
let line r ~budget =
  let rec scan k =
    if k + 2 > budget then raise (Fail Too_large)
    else if r.start + k >= r.stop then (fill r; scan k)
    else match Bytes.get r.buffer (r.start + k) with
      | '\n' -> raise (Fail Malformed)
      | '\r' -> crlf k
      | _ -> scan (k + 1)
  and crlf k =
    if r.start + k + 1 >= r.stop then (fill r; crlf k)
    else if Bytes.get r.buffer (r.start + k + 1) <> '\n' then raise (Fail Malformed)
    else (let text = Bytes.sub_string r.buffer r.start k in r.start <- r.start + k + 2; text) in
  scan 0

let is_digit = function '0' .. '9' -> true | _ -> false
let is_hex = function '0' .. '9' | 'a' .. 'f' | 'A' .. 'F' -> true | _ -> false
let text_char c = c = '\t' || (c >= ' ' && c <> '\127')
let token_char = function
  | 'a' .. 'z' | 'A' .. 'Z' | '0' .. '9' | '!' | '#' | '$' | '%' | '&' | '\'' | '*' | '+' | '-' | '.' | '^'
  | '_' | '`' | '|' | '~' -> true
  | _ -> false

let ows_trim s =
  let n = String.length s in
  let rec left i = if i < n && (s.[i] = ' ' || s.[i] = '\t') then left (i + 1) else i in
  let rec right j = if j > 0 && (s.[j - 1] = ' ' || s.[j - 1] = '\t') then right (j - 1) else j in
  let i = left 0 in String.sub s i (max 0 (right n - i))

let status_line text =
  if String.length text >= 13 && String.sub text 0 9 = "HTTP/1.1 " && is_digit text.[9] && is_digit text.[10]
     && is_digit text.[11] && text.[12] = ' ' && String.for_all text_char (String.sub text 13 (String.length text - 13))
  then (let status = int_of_string (String.sub text 9 3) in
        if status >= 100 && status <= 599 then status else raise (Fail Malformed))
  else raise (Fail Malformed)

let field text =
  match String.index_opt text ':' with
  | None | Some 0 -> raise (Fail Malformed)
  | Some i ->
      let name = String.sub text 0 i in
      let value = ows_trim (String.sub text (i + 1) (String.length text - i - 1)) in
      if String.for_all token_char name && String.for_all text_char value
      then (String.lowercase_ascii name, value) else raise (Fail Malformed)

(* [budget] is shared by every head of one response: all 100 Continue heads
   and the final head together fit in [max_head]. *)
let head r limits budget =
  let take () = let l = line r ~budget:!budget in budget := !budget - String.length l - 2; l in
  let status = status_line (take ()) in
  let rec fields acc count = match take () with
    | "" -> List.rev acc
    | text -> if count >= limits.max_headers then raise (Fail Too_large) else fields (field text :: acc) (count + 1) in
  status, fields [] 0

let framing ~head_request status headers =
  let values name = List.filter_map (fun (n, v) -> if n = name then Some v else None) headers in
  let informational_or_204 = status = 204 || status < 200 in
  let no_body = head_request || informational_or_204 || status = 304 in
  match values "content-length", values "transfer-encoding" with
  | _ :: _, _ :: _ | _ :: _ :: _, [] | [], _ :: _ :: _ -> raise (Fail Malformed)
  | [value], [] ->
      if value = "" || String.length value > 18 || not (String.for_all is_digit value) || informational_or_204
      then raise (Fail Malformed)
      else if no_body then `None else `Length (int_of_string value)
  | [], [coding] ->
      if String.lowercase_ascii coding <> "chunked" || informational_or_204 then raise (Fail Malformed)
      else if no_body then `None else `Chunked
  | [], [] -> if no_body then `None else raise (Fail Malformed)

let take_exact r n buffer =
  let remaining = ref n in
  while !remaining > 0 do
    if r.start = r.stop then fill r
    else begin
      let k = min !remaining (r.stop - r.start) in
      Buffer.add_subbytes buffer r.buffer r.start k; r.start <- r.start + k; remaining := !remaining - k end
  done

(* chunk = chunk-size *( ";" ext-name [ "=" ( token / quoted-string ) ] ),
   RFC 9112 7.1.1 without the optional whitespace (BWS) around ";" and "=".
   Extensions are validated and discarded. *)
let chunk_size text =
  let n = String.length text in
  let size_end = match String.index_opt text ';' with Some i -> i | None -> n in
  let size = String.sub text 0 size_end in
  if size = "" || String.length size > 15 || not (String.for_all is_hex size) then raise (Fail Malformed);
  let malformed () = raise (Fail Malformed) in
  let token_end i = let rec go j = if j < n && token_char text.[j] then go (j + 1) else j in go i in
  let qdtext c = c = '\t' || c = ' ' || c = '!' || (c >= '#' && c <= '[') || (c >= ']' && c <= '~') || c >= '\128' in
  let rec quoted i =
    if i >= n then malformed ()
    else match text.[i] with
      | '"' -> i + 1
      | '\\' -> if i + 1 < n && text_char text.[i + 1] then quoted (i + 2) else malformed ()
      | c -> if qdtext c then quoted (i + 1) else malformed () in
  let rec extensions i =
    if i < n then begin
      if text.[i] <> ';' then malformed ();
      let name_end = token_end (i + 1) in
      if name_end = i + 1 then malformed ();
      if name_end < n && text.[name_end] = '=' then
        if name_end + 1 < n && text.[name_end + 1] = '"' then extensions (quoted (name_end + 2))
        else (let value_end = token_end (name_end + 1) in
              if value_end = name_end + 1 then malformed () else extensions value_end)
      else extensions name_end end in
  extensions size_end;
  int_of_string ("0x" ^ size)

(* All chunk metadata of a message (every chunk-size line with extensions
   and CRLF, the CRLF after each chunk's data, the last-chunk line, every
   trailer line and the final CRLF) shares one wire budget of [max_head]
   plus the body bytes received so far (amendment E4). Exceeding it is
   Too_large, as for an oversize head, so the wire bytes of a chunked body
   are bounded by [2 * max_body + max_head]: ordinary chunk sizes always
   fit, while tiny chunks with long extensions or trailers run out. A
   chunk-size line is also capped at 1024 bytes and a trailer line at
   [max_head]. Credit is granted only for data already received. *)
let chunked r limits buffer =
  let used = ref 0 in
  let allowance () = limits.max_head + Buffer.length buffer - !used in
  let take cap = let l = line r ~budget:(min cap (allowance ())) in used := !used + String.length l + 2; l in
  let rec chunks () =
    let size = chunk_size (take 1024) in
    if size = 0 then trailers 0
    else begin
      if Buffer.length buffer + size > limits.max_body then raise (Fail Too_large);
      take_exact r size buffer;
      if allowance () < 2 then raise (Fail Too_large);
      (match take 2 with "" -> () | _ -> raise (Fail Malformed)
                       | exception Fail Too_large -> raise (Fail Malformed));
      chunks () end
  and trailers count = match take limits.max_head with
    | "" -> ()
    | text -> ignore (field text); if count + 1 > limits.max_headers then raise (Fail Too_large) else trailers (count + 1) in
  chunks ()

let read limits ~head_request source =
  let r = { source; buffer = Bytes.create (max 1024 (limits.max_head + 2)); start = 0; stop = 0; eof = false } in
  try
    let budget = ref limits.max_head in
    let rec response continues =
      let status, headers = head r limits budget in
      (* A 100 head carries no content, so any framing field in it is
         ambiguous and refused (framing raises Malformed for 1xx with
         Content-Length or Transfer-Encoding). *)
      if status = 100 && continues < 4 then (ignore (framing ~head_request:false status headers); response (continues + 1))
      else if status < 200 then raise (Fail Malformed) else status, headers in
    let status, headers = response 0 in
    let body = Buffer.create 1024 in
    (match framing ~head_request status headers with
     | `None -> ()
     | `Length n -> if n > limits.max_body then raise (Fail Too_large); take_exact r n body
     | `Chunked -> chunked r limits body);
    if r.start < r.stop then raise (Fail Malformed);
    Ok ({ status; headers; body = Buffer.contents body }, r)
  with Fail e -> Error e

(* Any count other than 0, including one outside the source contract, is
   `Extra. *)
let finish r =
  if r.eof then `End
  else
    let scratch = Bytes.create 1 in
    if r.source scratch 0 1 = 0 then `End else `Extra
