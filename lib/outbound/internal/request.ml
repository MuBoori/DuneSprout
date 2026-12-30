(* A secret is an object: polymorphic [compare] and [=] on objects look only
   at the object's unique identity, and [Hashtbl.hash] mixes only that
   identity, so none of them can answer with, or order by, the bytes. *)
type secret = < reveal : string >
let secret value =
  if String.length value >= 1 && String.length value <= 8192
     && String.for_all (fun c -> c = '\t' || (c >= ' ' && c <> '\127')) value
  then Some (object method reveal = value end) else None
let pp_secret ppf (_ : secret) = Format.pp_print_string ppf "<redacted>"

type header_value = Plain of string | Secret of secret
type t = { meth : Endpoint.meth; path : string; query : (string * string) list;
           headers : (string * header_value) list; body : string; idempotency_key : string option }
let make ~meth ~path ?(query = []) ?(headers = []) ?(body = "") ?idempotency_key () =
  { meth; path; query; headers; body; idempotency_key }

type refusal = Method_not_allowed | Path_refused | Header_refused | Body_too_large
type admitted = { endpoint : Endpoint.t; ameth : Endpoint.meth; target : string;
                  aheaders : (string * header_value) list; abody : string; key : string option }

let hex c = match c with
  | '0' .. '9' -> Some (Char.code c - 48) | 'a' .. 'f' -> Some (Char.code c - 87)
  | 'A' .. 'F' -> Some (Char.code c - 55) | _ -> None

let decoded s =
  let n = String.length s and b = Buffer.create (String.length s) in
  let rec go i =
    if i = n then Some (Buffer.contents b)
    else if s.[i] = '%' then
      if i + 2 >= n then None
      else match hex s.[i + 1], hex s.[i + 2] with
        | Some h, Some l -> Buffer.add_char b (Char.chr (h * 16 + l)); go (i + 3)
        | _ -> None
    else (Buffer.add_char b s.[i]; go (i + 1)) in
  go 0

(* A decoded segment that still holds a valid escape would decode again on a
   double-decoding server ([%252e] -> [%2e] -> [.]). *)
let has_escape d =
  let n = String.length d in
  let rec go i = i + 2 < n && ((d.[i] = '%' && hex d.[i + 1] <> None && hex d.[i + 2] <> None) || go (i + 1)) in
  go 0

(* IIS decodes [%uXXXX] as well: [%25u002e] -> [%u002e] -> [.]. *)
let has_u_escape d =
  let n = String.length d in
  let hex_at i = hex d.[i] <> None in
  let rec go i = i + 5 < n && ((d.[i] = '%' && (d.[i + 1] = 'u' || d.[i + 1] = 'U')
                                && hex_at (i + 2) && hex_at (i + 3) && hex_at (i + 4) && hex_at (i + 5)) || go (i + 1)) in
  go 0

(* The decoded text is valid UTF-8, so a byte match is a code-point match (E5). *)
let lookalikes = Framework_lookalikes.utf8

let contains text needle =
  let n = String.length needle in
  let rec go i = i + n <= String.length text && (String.sub text i n = needle || go (i + 1)) in
  go 0

(* Windows strips trailing spaces and dots from a name, so a base made only
   of dots and spaces ([..%20], [...], [.%20]) resolves like [.] or [..] (or
   like an empty segment). *)
let dot_like base = String.for_all (fun c -> c = '.' || c = ' ') base

(* Servlet-style servers drop [;params] from a segment before resolving dot
   segments, so the decoded text before the first [;] must be neither empty
   nor made only of dots and spaces. The escape, UTF-8 and look-alike checks
   cover the whole decoded segment, parameters included. *)
let segment_ok s =
  s <> "" && String.for_all (fun c -> Endpoint.(segment_char c) || c = '%') s &&
  match decoded s with
  | None -> false
  | Some d ->
      let base = match String.index_opt d ';' with Some i -> String.sub d 0 i | None -> d in
      base <> "" && not (dot_like base) && not (has_escape d) && not (has_u_escape d) && String.is_valid_utf_8 d &&
      not (List.exists (contains d) lookalikes) &&
      String.for_all (fun c -> c <> '/' && c <> '\\' && Char.code c >= 0x20 && Char.code c <> 0x7f) d

let relative_ok p =
  p = "" || (String.length p <= 2048 &&
             let segments = String.split_on_char '/' p in
             let segments = match List.rev segments with "" :: (_ :: _ as rest) -> List.rev rest | _ -> segments in
             List.for_all segment_ok segments)

let encode s =
  let b = Buffer.create (String.length s) in
  String.iter (fun c -> match c with
    | 'A' .. 'Z' | 'a' .. 'z' | '0' .. '9' | '-' | '.' | '_' | '~' -> Buffer.add_char b c
    | c -> Buffer.add_string b (Printf.sprintf "%%%02X" (Char.code c))) s;
  Buffer.contents b

(* Header names are compared lowercased with [_] read as [-]: CGI/WSGI-style
   backends map both to the same variable. *)
let normal_name name = String.map (fun c -> if c = '_' then '-' else c) (String.lowercase_ascii name)

(* Forwarding headers describe the proxy path and are set by proxies, never
   by application code: [Forwarded], [Via] and every [X-Forwarded*] name. *)
let forwarding key = key = "forwarded" || key = "via" || String.starts_with ~prefix:"x-forwarded" key

(* Headers that tunnel a method past the endpoint's method set, rewrite the
   path past its prefix, override the host, or claim a client address. *)
let method_override = ["x-http-method-override"; "x-http-method"; "x-method-override"]
let url_rewrite = ["x-original-url"; "x-rewrite-url"]
let host_override = ["x-original-host"; "x-host"; "x-forwarded-server"]
let client_ip = ["x-real-ip"; "true-client-ip"; "x-client-ip"; "x-originating-ip"; "cf-connecting-ip"; "client-ip"]
let overriding key = List.exists (List.mem key) [method_override; url_rewrite; host_override; client_ip]

let value_ok v = String.length v <= 8192 && String.for_all (fun c -> c = '\t' || (c >= ' ' && c <> '\127')) v

(* Every check of a request against an endpoint: [admit] runs them for a
   caller's request and [redirect] for a rewritten one. *)
let check_request endpoint request =
  let ( let* ) = Result.bind in
  let check condition refusal = if condition then Ok () else Error refusal in
  let* () = check (List.mem request.meth (Endpoint.methods endpoint)) Method_not_allowed in
  let* () = check (relative_ok request.path) Path_refused in
  let* () = check (List.length request.query <= 64 &&
                   List.for_all (fun (k, v) -> k <> "" && String.length k <= 1024 && String.length v <= 1024) request.query)
                  Path_refused in
  let names = List.map (fun (n, _) -> normal_name n) request.headers in
  let credentials = List.map normal_name (Endpoint.credential_headers endpoint) in
  let header_ok (name, value) =
    let lower = String.lowercase_ascii name in
    let key = normal_name name in
    lower <> "" && String.length lower <= 64 && String.for_all Endpoint.token_char lower
    && not (List.mem key Endpoint.framework_owned) && not (String.starts_with ~prefix:"proxy-" key)
    && not (forwarding key) && not (overriding key)
    && (match value with Plain v -> value_ok v && not (List.mem key credentials) | Secret _ -> true) in
  let* () = check (List.length request.headers <= 64 && List.for_all header_ok request.headers
                   && List.length (List.sort_uniq String.compare names) = List.length names) Header_refused in
  let* () = check (match request.idempotency_key with
                   | None -> true
                   | Some k -> String.length k >= 1 && String.length k <= 128
                               && String.for_all (function 'A' .. 'Z' | 'a' .. 'z' | '0' .. '9' | '-' | '_' | '.' | ':' -> true
                                                           | _ -> false) k) Header_refused in
  check (String.length request.body <= (Endpoint.limits endpoint).max_request_body) Body_too_large

let admit endpoint request =
  Result.map (fun () ->
  let query = match request.query with
    | [] -> "" | q -> "?" ^ String.concat "&" (List.map (fun (k, v) -> encode k ^ "=" ^ encode v) q) in
  { endpoint; ameth = request.meth; target = Endpoint.path_prefix endpoint ^ request.path ^ query;
    aheaders = List.map (fun (n, v) -> String.lowercase_ascii n, v) request.headers;
    abody = request.body; key = request.idempotency_key }) (check_request endpoint request)

(* A received query as the decoded pairs a caller would have given, or [None]
   if it holds a character no query may hold or an invalid escape. *)
let query_pairs text =
  let pair item =
    let key, value = match String.index_opt item '=' with
      | Some i -> String.sub item 0 i, String.sub item (i + 1) (String.length item - i - 1)
      | None -> item, "" in
    match decoded key, decoded value with Some key, Some value -> Some (key, value) | _ -> None in
  if not (String.for_all (fun c -> Endpoint.segment_char c || c = '%' || c = '/' || c = '?') text) then None
  else if text = "" then Some []
  else
    let items = String.split_on_char '&' text in
    let pairs = List.filter_map pair items in
    if List.length pairs = List.length items then Some pairs else None

(* The method and body after a redirect with [status]. *)
let rewritten a ~status = match status, a.ameth with
  | 303, Endpoint.Head -> Endpoint.Head, ""
  | 303, _ -> Endpoint.Get, ""
  | _, meth -> meth, a.abody

let redirect_has_body a ~status = snd (rewritten a ~status) <> ""

let redirect a ~target ~path ~query ~status =
  let prefix = Endpoint.path_prefix target in
  let pairs = Option.fold ~none:(Some []) ~some:query_pairs query in
  match String.starts_with ~prefix path, pairs with
  | false, _ | _, None -> Error Path_refused
  | true, Some pairs ->
      let relative = String.sub path (String.length prefix) (String.length path - String.length prefix) in
      let meth, body = rewritten a ~status in
      (* A 303 leaves the body behind, and with it the headers that describe
         it (E12; RFC 9110 15.4). *)
      let headers = if status <> 303 then a.aheaders
        else List.filter (fun (name, _) -> not (String.starts_with ~prefix:"content-" (normal_name name))) a.aheaders in
      (* The checks judge the decoded pairs; the query is sent as received. *)
      Result.map (fun () ->
        { a with endpoint = target; ameth = meth; abody = body; aheaders = headers;
                 target = path ^ Option.fold ~none:"" ~some:(fun q -> "?" ^ q) query })
        (check_request target { meth; path = relative; query = pairs; headers; body;
                                idempotency_key = a.key })

let meth a = a.ameth
let endpoint a = a.endpoint
let retry_eligible a = Endpoint.idempotent_method a.ameth || Option.is_some a.key

let wire a ~drop_credentials =
  let e = a.endpoint in
  let host = if Endpoint.port e = 443 then Endpoint.host e else Endpoint.host e ^ ":" ^ string_of_int (Endpoint.port e) in
  let b = Buffer.create (512 + String.length a.abody) in
  let line k v = Buffer.add_string b k; Buffer.add_string b ": "; Buffer.add_string b v; Buffer.add_string b "\r\n" in
  Buffer.add_string b (Endpoint.method_label a.ameth ^ " " ^ a.target ^ " HTTP/1.1\r\n");
  line "Host" host; line "Connection" "close"; line "Accept-Encoding" "identity";
  (match a.ameth, a.abody with
   | (Endpoint.Get | Endpoint.Head | Endpoint.Options | Endpoint.Delete), "" -> ()
   | _ -> line "Content-Length" (string_of_int (String.length a.abody)));
  Option.iter (line "Idempotency-Key") a.key;
  List.iter (fun (name, value) -> match value with
    | Plain v -> line name v
    | Secret s -> if not drop_credentials then line name s#reveal) a.aheaders;
  Buffer.add_string b "\r\n"; Buffer.add_string b a.abody;
  Buffer.contents b

module Recorded = struct
  type value = Plain of string | Redacted
  type t = { meth : Endpoint.meth; target : string; headers : (string * value) list; keyed : bool;
             body : < bytes : string > }
  let meth t = t.meth
  let target t = t.target
  let headers t = t.headers
  let keyed t = t.keyed
  let body t = t.body#bytes
end

(* The object holds the body alone: it must not lead to a secret of [a]. *)
let recorded a ~drop_credentials =
  let header (name, value) = match value with
    | Plain text -> Some (name, Recorded.Plain text)
    | Secret _ -> if drop_credentials then None else Some (name, Recorded.Redacted) in
  let bytes = a.abody in
  { Recorded.meth = a.ameth; target = a.target; headers = List.filter_map header a.aheaders;
    keyed = Option.is_some a.key; body = object method bytes = bytes end }
