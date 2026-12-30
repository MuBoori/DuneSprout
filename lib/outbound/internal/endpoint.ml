type meth = Get | Head | Post | Put | Patch | Delete | Options

let method_label = function
  | Get -> "GET" | Head -> "HEAD" | Post -> "POST" | Put -> "PUT"
  | Patch -> "PATCH" | Delete -> "DELETE" | Options -> "OPTIONS"

let idempotent_method = function
  | Get | Head | Put | Delete | Options -> true
  | Post | Patch -> false

let is_digit = function '0' .. '9' -> true | _ -> false
let is_hex = function '0' .. '9' | 'a' .. 'f' -> true | _ -> false

let parse_ipv4 text =
  match String.split_on_char '.' text with
  | [_; _; _; _] as parts ->
      let octet s = match int_of_string_opt s with
        | Some n when n >= 0 && n <= 255 && string_of_int n = s -> Some (Char.chr n)
        | _ -> None in
      let octets = List.filter_map octet parts in
      if List.length octets = 4 then Some (String.init 4 (List.nth octets)) else None
  | _ -> None

let parse_ipv6 text =
  let group s = String.length s >= 1 && String.length s <= 4 && String.for_all is_hex s in
  let groups s =
    if s = "" then Some []
    else
      let parts = String.split_on_char ':' s in
      if List.for_all group parts then Some (List.map (fun g -> int_of_string ("0x" ^ g)) parts) else None in
  let rec double i =
    if i + 1 >= String.length text then None
    else if text.[i] = ':' && text.[i + 1] = ':' then Some i else double (i + 1) in
  let words = match double 0 with
    | None -> (match groups text with Some g when List.length g = 8 -> Some g | _ -> None)
    | Some i ->
        let left = String.sub text 0 i and right = String.sub text (i + 2) (String.length text - i - 2) in
        if right <> "" && right.[0] = ':' then None
        else match groups left, groups right with
          | Some l, Some r when List.length l + List.length r <= 7 ->
              Some (l @ List.init (8 - List.length l - List.length r) (fun _ -> 0) @ r)
          | _ -> None in
  Option.map (fun ws ->
    String.init 16 (fun k -> let w = List.nth ws (k / 2) in
      Char.chr (if k mod 2 = 0 then w lsr 8 else w land 0xff))) words

let parse_address text = match parse_ipv4 text with Some raw -> Some raw | None -> parse_ipv6 text

type range = { network : string; prefix : int }

let mask_byte prefix i = let keep = max 0 (min 8 (prefix - 8 * i)) in (0xff lsl (8 - keep)) land 0xff

let range text =
  let text = String.lowercase_ascii text in
  match String.index_opt text '/' with
  | None -> None
  | Some i ->
      let address = String.sub text 0 i and bits = String.sub text (i + 1) (String.length text - i - 1) in
      match parse_address address, int_of_string_opt bits with
      | Some network, Some prefix
        when string_of_int prefix = bits && prefix >= 1 && prefix <= 8 * String.length network
             && List.for_all (fun i -> Char.code network.[i] land lnot (mask_byte prefix i) land 0xff = 0)
                  (List.init (String.length network) Fun.id) -> Some { network; prefix }
      | _ -> None

let contains { network; prefix } raw =
  String.length raw = String.length network &&
  List.for_all (fun i -> Char.code raw.[i] land mask_byte prefix i = Char.code network.[i] land mask_byte prefix i)
    (List.init (String.length raw) Fun.id)

(* RFC 5952: lowercase, no leading zeros, the longest run of two or more zero
   groups (leftmost on a tie) compressed to "::". *)
let address_text raw =
  if String.length raw = 4 then String.concat "." (List.init 4 (fun i -> string_of_int (Char.code raw.[i])))
  else
    let words = Array.init 8 (fun i -> Char.code raw.[2 * i] * 256 + Char.code raw.[2 * i + 1]) in
    let rec scan i (best_start, best_len) =
      if i >= 8 then (best_start, best_len)
      else if words.(i) <> 0 then scan (i + 1) (best_start, best_len)
      else
        let rec stop j = if j < 8 && words.(j) = 0 then stop (j + 1) else j in
        let j = stop i in
        scan j (if j - i > best_len then (i, j - i) else (best_start, best_len)) in
    let groups a b = String.concat ":" (List.init (b - a) (fun k -> Printf.sprintf "%x" words.(a + k))) in
    match scan 0 (0, 0) with
    | start, len when len >= 2 -> groups 0 start ^ "::" ^ groups (start + len) 8
    | _ -> groups 0 8

let range_label { network; prefix } = address_text network ^ "/" ^ string_of_int prefix

type endpoint_class = External | Internal of range list
type limits = { max_request_body : int; max_response_head : int; max_response_headers : int; max_response_body : int }
type timeouts = { resolve_ms : int; connect_ms : int; handshake_ms : int; idle_ms : int; total_ms : int }
type redirect_policy = Refuse_redirects | Follow_declared of { max_hops : int }
type retry_policy = No_retries
  | Retry of { attempts : int; base_backoff_ms : int; max_backoff_ms : int; retry_statuses : int list }
type declaration_error = Invalid_name | Invalid_host | Ip_literal_host | Invalid_port | Invalid_methods
  | Invalid_path_prefix | Invalid_credential_header | Invalid_limits | Invalid_timeouts
  | Invalid_redirect_policy | Invalid_retry_policy | Invalid_concurrency | Invalid_ranges

type t = {
  name : string; endpoint_class : endpoint_class; host : string; port : int; methods : meth list;
  path_prefix : string; credential_headers : string list; limits : limits; timeouts : timeouts;
  redirects : redirect_policy; retries : retry_policy; max_concurrent : int;
}

(* WHATWG URL "ends in a number": the last label is all decimal digits, or
   "0x" followed by zero or more hex digits (a bare "0x" is the number 0).
   Applied to lowercased text. *)
let numeric_label l =
  l <> "" && (String.for_all is_digit l ||
              (String.length l >= 2 && String.sub l 0 2 = "0x" && String.for_all is_hex (String.sub l 2 (String.length l - 2))))

(* RFC 3492 Punycode with base 36 and lowercase digits only, because hosts
   are lowercased first. Every step is bounded, so overflow is impossible:
   inputs are at most 59 characters, and any code point that leaves the
   Unicode range is refused. *)
module Punycode = struct
  let base = 36 and tmin = 1 and tmax = 26 and skew = 38 and damp = 700 and initial_bias = 72 and initial_n = 0x80
  let limit = 1 lsl 40

  let adapt delta numpoints first =
    let delta = if first then delta / damp else delta / 2 in
    let delta = delta + delta / numpoints in
    let rec go delta k =
      if delta > ((base - tmin) * tmax) / 2 then go (delta / (base - tmin)) (k + base)
      else k + (((base - tmin + 1) * delta) / (delta + skew)) in
    go delta 0

  let threshold k bias = if k <= bias then tmin else if k >= bias + tmax then tmax else k - bias

  let digit_value = function
    | 'a' .. 'z' as c -> Some (Char.code c - Char.code 'a')
    | '0' .. '9' as c -> Some (Char.code c - Char.code '0' + 26)
    | _ -> None

  let insert_at i x l =
    let rec go i = function
      | rest when i = 0 -> x :: rest
      | y :: rest -> y :: go (i - 1) rest
      | [] -> [x] in
    go i l

  (* Decodes the text after "xn--" to code points, or None. *)
  let decode text =
    let len = String.length text in
    let basic_end = match String.rindex_opt text '-' with Some b -> b | None -> 0 in
    let basic = List.init basic_end (fun i -> Char.code text.[i]) in
    let start = if basic_end > 0 then basic_end + 1 else 0 in
    let rec integer pos i w k bias =
      if pos >= len || i > limit || w > limit then None
      else match digit_value text.[pos] with
        | None -> None
        | Some d ->
            let i = i + d * w in
            let t = threshold k bias in
            if d < t then Some (pos + 1, i) else integer (pos + 1) i (w * (base - t)) (k + base) bias in
    let rec loop pos n i bias output count =
      if pos >= len then Some output
      else match integer pos i 1 base bias with
        | None -> None
        | Some (pos, i') ->
            let count = count + 1 in
            let bias = adapt (i' - i) count (i = 0) in
            let n = n + i' / count and i = i' mod count in
            if n > 0x10FFFF then None
            else loop pos n (i + 1) bias (insert_at i n output) count in
    loop start initial_n 0 initial_bias basic (List.length basic)

  (* A valid A-label decodes to at least one non-ASCII code point, with no C1
     controls, surrogates or noncharacters. For lowercase LDH text that does
     not start with '-', RFC 3492 decoding is unique and reversible, so the
     RFC 5891 5.4 re-encode round trip adds nothing. A differential check
     against Python's codec found no counterexample (fix round 1 evidence).
     This does not check the IDNA2008 code point tables. The non-ASCII
     conjunct is defence in depth: an LDH label cannot end in '-', so its
     encoded part is non-empty and inserts a code point of at least 0x80. *)
  let valid_a_label label =
    String.length label > 4 && String.sub label 0 4 = "xn--" &&
    let text = String.sub label 4 (String.length label - 4) in
    match decode text with
    | None -> false
    | Some points ->
        List.exists (fun c -> c >= 0x80) points
        && List.for_all (fun c -> c >= 0 && (c < 0x80 || (c >= 0xA0 && not (c >= 0xD800 && c <= 0xDFFF)
                                                         && not (c >= 0xFDD0 && c <= 0xFDEF) && c land 0xFFFE <> 0xFFFE)))
             points
end

let normalize_host text =
  let host = String.lowercase_ascii text in
  let labels = String.split_on_char '.' host in
  let last = List.nth labels (List.length labels - 1) in
  if String.exists (fun c -> c = ':' || c = '[' || c = ']') host || numeric_label last
  then Error Ip_literal_host
  else
    let label l =
      let n = String.length l in
      n >= 1 && n <= 63 && l.[0] <> '-' && l.[n - 1] <> '-'
      && String.for_all (function 'a' .. 'z' | '0' .. '9' | '-' -> true | _ -> false) l
      && (not (String.length l >= 4 && String.sub l 0 4 = "xn--") || Punycode.valid_a_label l) in
    if String.length host >= 1 && String.length host <= 253 && List.for_all label labels then Ok host
    else Error Invalid_host

let valid_name name =
  let n = String.length name in
  n >= 1 && n <= 63 && (match name.[0] with 'a' .. 'z' -> true | _ -> false) && name.[n - 1] <> '-'
  && String.for_all (function 'a' .. 'z' | '0' .. '9' | '-' -> true | _ -> false) name

let segment_char = function
  | 'A' .. 'Z' | 'a' .. 'z' | '0' .. '9' | '-' | '.' | '_' | '~' | '!' | '$' | '&' | '\'' | '(' | ')'
  | '*' | '+' | ',' | ';' | '=' | ':' | '@' -> true
  | _ -> false

let valid_prefix p =
  let n = String.length p in
  p = "/" ||
  (n >= 2 && n <= 256 && p.[0] = '/' && p.[n - 1] = '/' &&
   List.for_all (fun s -> s <> "" && s <> "." && s <> ".." && String.for_all segment_char s)
     (String.split_on_char '/' (String.sub p 1 (n - 2))))

let token_char = function
  | 'a' .. 'z' | '0' .. '9' | '!' | '#' | '$' | '%' | '&' | '\'' | '*' | '+' | '-' | '.' | '^' | '_'
  | '`' | '|' | '~' -> true
  | _ -> false

let framework_owned = ["host"; "connection"; "keep-alive"; "transfer-encoding"; "te"; "trailer"; "upgrade";
                       "content-length"; "expect"; "accept-encoding"; "idempotency-key"]

let always_secret = ["authorization"; "cookie"; "proxy-authorization"]

(* Declared names are normalised like request header names (lowercase, [_]
   read as [-]; E5), so an underscore spelling names the same secret header
   and cannot smuggle a framework-owned name past the check. *)
let credential_names declared =
  let lowered = List.map (fun n -> String.map (fun c -> if c = '_' then '-' else c) (String.lowercase_ascii n))
      declared in
  if List.for_all (fun n -> n <> "" && String.length n <= 64 && String.for_all token_char n
                            && not (List.mem n framework_owned)) lowered
  then Some (List.sort_uniq String.compare (always_secret @ lowered)) else None

let retryable_statuses = [408; 425; 429; 500; 502; 503; 504]
let between low high v = v >= low && v <= high

(* Spec Amendment 2: an internal range is at most /8 (IPv4) or /32 (IPv6), and
   a single-address range naming a cloud metadata address (169.254.169.254,
   100.100.100.200 or fd00:ec2::254) is refused. Admission refuses metadata
   addresses inside any range, including embedded IPv4 forms (Address.admit). *)
let metadata_addresses =
  ["\xa9\xfe\xa9\xfe"; "\x64\x64\x64\xc8"; "\xfd\x00\x0e\xc2" ^ String.make 10 '\000' ^ "\x02\x54"]

(* Controller clarification of Amendment 2 (re-review I-A): an IPv6 range that
   overlaps an IPv4-embedding prefix is refused, so the /8 IPv4 limit cannot be
   bypassed through IPv6. Overlap means either range contains the other, which
   for prefixes is: they agree on the shorter prefix length. IPv4-embedded
   answers are checked against IPv4 ranges by their embedded address instead. *)
let ipv4_embedding_prefixes =
  List.map (fun text -> match range text with Some r -> r | None -> assert false)
    ["::/96"; "::ffff:0:0/96"; "::ffff:0:0:0/96"; "64:ff9b::/96"; "64:ff9b:1::/48"; "2002::/16"]

let overlaps a b =
  String.length a.network = String.length b.network
  && contains { network = a.network; prefix = min a.prefix b.prefix } b.network

(* Fix round 4 (re-review I-1, option (a)): exactly ::1/128 is carved out of the
   ::/96 overlap refusal. Address.admit never unwraps ::1 to IPv4, so this range
   admits only IPv6 loopback, dialled as IPv6 ::1. Every other range overlapping
   an embedding prefix (::/128, ::/127, ...) stays refused. *)
let ipv6_loopback = { network = String.make 15 '\000' ^ "\001"; prefix = 128 }

(* Fix round 4: dialling 0.0.0.0/8 reaches the local host on Linux and macOS, so
   no internal range may overlap it. Admission also refuses any internal answer
   whose (possibly unwrapped) IPv4 address is in 0.0.0.0/8 (Address.admit). *)
let this_network = { network = String.make 4 '\000'; prefix = 8 }

let permitted_range ({ network; prefix } as r) =
  let bits = 8 * String.length network in
  prefix >= (if bits = 32 then 8 else 32)
  && not (prefix = bits && List.mem network metadata_addresses)
  && not (overlaps r this_network)
  && (r = ipv6_loopback || not (List.exists (overlaps r) ipv4_embedding_prefixes))

let declare ~name ~endpoint_class ~host ~port ~methods ~path_prefix ?(credential_headers = []) ~limits
    ~timeouts ?(redirects = Refuse_redirects) ?(retries = No_retries) ~max_concurrent () =
  let ( let* ) = Result.bind in
  let check condition error = if condition then Ok () else Error error in
  let* () = check (valid_name name) Invalid_name in
  let* host = normalize_host host in
  let* () = check (between 1 65535 port) Invalid_port in
  let* () = check (methods <> [] && List.length (List.sort_uniq compare methods) = List.length methods) Invalid_methods in
  let* () = check (valid_prefix path_prefix) Invalid_path_prefix in
  let* credential_headers = Option.to_result ~none:Invalid_credential_header (credential_names credential_headers) in
  let* () = check (between 0 (16 * 1024 * 1024) limits.max_request_body
                   && between 256 65536 limits.max_response_head && between 1 256 limits.max_response_headers
                   && between 0 (64 * 1024 * 1024) limits.max_response_body) Invalid_limits in
  let* () = check (List.for_all (between 1 600_000)
                     [timeouts.resolve_ms; timeouts.connect_ms; timeouts.handshake_ms; timeouts.idle_ms; timeouts.total_ms]
                   && timeouts.total_ms >= max timeouts.resolve_ms (max timeouts.connect_ms timeouts.handshake_ms))
                  Invalid_timeouts in
  let* () = check (match redirects with Refuse_redirects -> true | Follow_declared { max_hops } -> between 1 10 max_hops)
                  Invalid_redirect_policy in
  let* () = check (match retries with
                   | No_retries -> true
                   | Retry { attempts; base_backoff_ms; max_backoff_ms; retry_statuses } ->
                       between 2 5 attempts && between 1 60_000 base_backoff_ms
                       && between base_backoff_ms 60_000 max_backoff_ms
                       && List.for_all (fun s -> List.mem s retryable_statuses) retry_statuses
                       && List.length (List.sort_uniq compare retry_statuses) = List.length retry_statuses)
                  Invalid_retry_policy in
  let* () = check (between 1 64 max_concurrent) Invalid_concurrency in
  let* () = check (match endpoint_class with External -> true | Internal ranges ->
                     between 1 16 (List.length ranges)
                     && List.length (List.sort_uniq compare ranges) = List.length ranges
                     && List.for_all permitted_range ranges)
                  Invalid_ranges in
  Ok { name; endpoint_class; host; port; methods; path_prefix; credential_headers; limits; timeouts;
       redirects; retries; max_concurrent }

let name t = t.name
let endpoint_class t = t.endpoint_class
let host t = t.host
let port t = t.port
let methods t = t.methods
let path_prefix t = t.path_prefix
let credential_headers t = t.credential_headers
let limits t = t.limits
let timeouts t = t.timeouts
let redirects t = t.redirects
let retries t = t.retries
let max_concurrent t = t.max_concurrent
