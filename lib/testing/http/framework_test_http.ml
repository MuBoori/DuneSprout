module W = Framework_test_wire
module App = Framework_http.Http
module Url = Framework_core.Safe_url
module Names = Map.Make (String)

type error = Invalid_input | Closed | Busy | Timeout | Transport | Too_large | Invalid_response | Listener | Missing_cookie
type assertion = Status_mismatch | Redirect_mismatch | Cookie_mismatch | Body_mismatch | Media_mismatch | Invalid_json | Route_mismatch
type same_site = Lax | Strict
type cookie = {http_only:bool; secure:bool; same_site:same_site option; cleared:bool}
type cookie_value = {attributes:cookie; value:string}
type response = {status:int; fields:(string * string) list; body:string; cookies:cookie_value Names.t}
type client = {origin:string; host:string; exchange:string -> string; domain:Domain.id; mutable live:bool}
type session = {client:client; busy:bool Atomic.t; mutable jar:cookie_value Names.t}

let header_limit = 16_384
let body_limit = 262_144
let form_limit = 8192
let ( let* ) = Result.bind
let check error condition = if condition then Ok () else Error error
let loopback = Eio.Net.Ipaddr.V4.loopback

let with_loopback ~net ~clock ~port f =
  if port < 1 || port > 65_535 then Error Invalid_input else
  let host = Printf.sprintf "127.0.0.1:%d" port in
  let exchange wire =
    Eio.Time.Timeout.run_exn (Eio.Time.Timeout.seconds clock 5.) (fun () ->
      Eio.Switch.run (fun sw ->
        let flow = Eio.Net.connect ~sw net (`Tcp (loopback,port)) in
        Eio.Flow.copy_string wire flow;
        W.read ~limit:(header_limit + body_limit + 4) flow)) in
  let client = {origin="http://" ^ host; host; exchange; domain=Domain.self (); live=true} in
  Ok (Fun.protect ~finally:(fun () -> client.live <- false) (fun () -> f client))

let with_app ~net ~clock ?request_timeout app f =
  Eio.Switch.run @@ fun sw ->
  let startup, ready = Eio.Promise.create () in
  Eio.Fiber.fork_daemon ~sw (fun () ->
    (match Framework_http_bootstrap.run ~sw ~net ~clock ~port:0 ?request_timeout
        ~on_listening:(fun port -> Eio.Promise.resolve ready (Ok port)) app with
     | Error _ -> ignore (Eio.Promise.try_resolve ready (Error Listener))
     | Ok () -> ());
    `Stop_daemon);
  let* port = Eio.Promise.await startup in
  with_loopback ~net ~clock ~port f

let session client = {client; busy=Atomic.make false; jar=Names.empty}
let client_open client = client.domain = Domain.self () && client.live
let has_cookie session name =
  client_open session.client && Names.mem name session.jar

let cr_split value =
  List.map (fun line ->
    if not (String.ends_with ~suffix:"\r" line) then raise W.Malformed;
    String.sub line 0 (String.length line-1))
    (String.split_on_char '\n' value)

let fields name headers = List.filter_map (fun (key,value) -> if key=name then Some value else None) headers

let cookie field =
  let valid_value c = let n = Char.code c in n=0x21 || (n>=0x23 && n<=0x2b) ||
    (n>=0x2d && n<=0x3a) || (n>=0x3c && n<=0x5b) || (n>=0x5d && n<=0x7e) in
  match List.map String.trim (String.split_on_char ';' field) with
  | pair :: attributes ->
      let name,value = W.split '=' pair in
      if String.length name > 64 || not (W.token name) || String.length value > 512 ||
         not (String.for_all valid_value value) then raise W.Malformed;
      let flags = List.map String.lowercase_ascii attributes in
      if List.length flags <> List.length (List.sort_uniq String.compare flags) ||
         not (List.mem "path=/" flags) then raise W.Malformed;
      let http_only,secure,same_site,cleared = List.fold_left (fun (http_only,secure,same_site,cleared) -> function
        | "path=/" -> http_only,secure,same_site,cleared
        | "httponly" -> true,secure,same_site,cleared
        | "secure" -> http_only,true,same_site,cleared
        | "samesite=lax" when same_site=None -> http_only,secure,Some Lax,cleared
        | "samesite=strict" when same_site=None -> http_only,secure,Some Strict,cleared
        | "max-age=0" -> http_only,secure,same_site,true
        | _ -> raise W.Malformed) (false,false,None,false) flags in
      if (value="") <> cleared then raise W.Malformed;
      name,{attributes={http_only;secure;same_site;cleared};value}
  | [] -> raise W.Malformed

let parse ~head wire =
  let rec find i =
    if i > header_limit then raise W.Limit;
    if i + 4 > String.length wire then raise W.Malformed;
    if wire.[i]='\r' && String.sub wire i 4="\r\n\r\n" then i else find (i+1) in
  let boundary = find 0 in
  let size = String.length wire-boundary-4 in
  if size > body_limit then raise W.Limit;
  let before = String.sub wire 0 (boundary+2) in
  let lines = cr_split (String.sub before 0 (String.length before-1)) in
  match lines with
  | status :: headers when List.compare_length_with headers 64 <= 0 ->
      if String.length status < 13 || not (String.starts_with ~prefix:"HTTP/1.1 " status)
          || status.[12] <> ' ' then raise W.Malformed;
      let reason = String.sub status 13 (String.length status - 13) in
      if not (String.for_all (fun c -> Char.code c >= 32 && c <> '\127') reason)
      then raise W.Malformed;
      let status = W.canonical_nat (String.sub status 9 3) in
      if status < 200 || status > 599 then raise W.Malformed;
      let headers = List.map (fun header ->
        let name,value = W.split ':' header in
        if not (W.token name) ||
           not (String.for_all (fun c -> c='\t' || (Char.code c>=32 && Char.code c<>127)) value)
        then raise W.Malformed;
        String.lowercase_ascii name,String.trim value) headers in
      if fields "transfer-encoding" headers <> [] then raise W.Malformed;
      let expected = match fields "content-length" headers with
        | [value] -> Some (W.canonical_nat value)
        | [] -> None
        | _ -> raise W.Malformed in
      if status=204 && Option.is_some expected then raise W.Malformed;
      if head || status=204 || status=304 then (
        if size <> 0 then raise W.Malformed)
      else if expected <> Some size then raise W.Malformed;
      let cookies = List.fold_left (fun jar value -> let name,value = cookie value in
        if Names.mem name jar || Names.cardinal jar >= 16 then raise W.Malformed;
        Names.add name value jar) Names.empty (fields "set-cookie" headers) in
      {status;fields=headers;body=String.sub wire (boundary+4) size;cookies}
  | _ -> raise W.Malformed

let cookie_header jar =
  let values = Names.fold (fun name cookie values ->
    if cookie.attributes.secure then values else (name ^ "=" ^ cookie.value) :: values) jar [] in
  match values with [] -> "" | _ -> "Cookie: " ^ String.concat "; " values ^ "\r\n"

let request session ~meth ~extra target body =
  let client = session.client in
  let path = Url.to_string target in
  if not (client_open client) then Error Closed
  else if String.length path > 2048 || String.contains path '#' ||
          not (String.for_all (fun ch -> Char.code ch >= 33 && Char.code ch <= 126) path) then Error Invalid_input
  else if not (Atomic.compare_and_set session.busy false true) then Error Busy
  else Fun.protect ~finally:(fun () -> Atomic.set session.busy false) (fun () ->
    try
      let wire = Printf.sprintf "%s %s HTTP/1.1\r\nHost: %s\r\nConnection: close\r\n%s%s\r\n%s"
          meth path client.host (cookie_header session.jar) extra body in
      let response = parse ~head:(meth="HEAD") (client.exchange wire) in
      if not (client_open client) then Error Closed else
      let jar = Names.fold (fun name value jar ->
        if value.attributes.cleared then Names.remove name jar else Names.add name value jar) response.cookies session.jar in
      if Names.cardinal jar > 16 then Error Too_large
      else (session.jar <- jar; Ok response)
    with
    | Eio.Time.Timeout -> Error Timeout
    | Eio.Io _ -> Error Transport
    | W.Limit -> Error Too_large
    | W.Malformed -> Error Invalid_response
    | exn when not (W.must_propagate exn) -> Error Transport)

let get ?(json_api=false) session target =
  let extra = if json_api then "Accept: application/vnd.api+json\r\n" else "" in
  request session ~meth:"GET" ~extra target ""
let head session target = request session ~meth:"HEAD" ~extra:"" target ""

let form_component text =
  let buffer = Buffer.create (String.length text) in
  String.iter (function
    | 'a' .. 'z' | 'A' .. 'Z' | '0' .. '9' | '_' | '-' | '.' | '~' as ch -> Buffer.add_char buffer ch
    | ch -> Printf.bprintf buffer "%%%02X" (Char.code ch)) text;
  Buffer.contents buffer

let post_form ?csrf_cookie session target fields =
  if not (client_open session.client) then Error Closed
  else if List.compare_length_with fields 32 > 0 ||
          not (List.for_all (fun (key,value) -> String.length key <= 64 && W.token key &&
            key <> "_token" && String.length value <= 1024) fields) then Error Invalid_input
  else
    let* fields = match csrf_cookie with
      | None -> Ok fields
      | Some name ->
          (match Names.find_opt name session.jar with
           | Some cookie when not cookie.attributes.secure && cookie.attributes.http_only ->
               Ok (("_token",cookie.value) :: fields)
           | _ -> Error Missing_cookie) in
    let body = String.concat "&" (List.map (fun (name,value) ->
      form_component name ^ "=" ^ form_component value) fields) in
    if String.length body > form_limit then Error Too_large else
    let extra = Printf.sprintf "Origin: %s\r\nContent-Type: application/x-www-form-urlencoded\r\nContent-Length: %d\r\n"
        session.client.origin (String.length body) in
    request session ~meth:"POST" ~extra target body

let expect_status response expected = check Status_mismatch (response.status=expected)
let expect_redirect response ~status url =
  check Redirect_mismatch (response.status=status && List.mem status [301;302;303;307;308] &&
    fields "location" response.fields = [Url.to_string url])
let expect_cookie response ~name expected =
  check Cookie_mismatch (Option.map (fun value -> value.attributes)
    (Names.find_opt name response.cookies) = expected)
let expect_media_type response expected =
  let matches = match fields "content-type" response.fields with
    | [value] ->
        let media = match String.index_opt value ';' with
          | None -> value | Some i -> String.sub value 0 i in
        String.equal (String.lowercase_ascii (String.trim media)) (String.lowercase_ascii expected)
    | _ -> false in
  check Media_mismatch matches
let expect_text response expected = check Body_mismatch (response.body=expected)
let expect_json response expected =
  try check Body_mismatch (W.equal_json response.body expected) with W.Malformed -> Error Invalid_json
let expect_route app ~name ~meth path =
  check Route_mismatch (List.exists (fun (entry:App.manifest_entry) ->
    entry.name=name && entry.meth=meth && entry.path=Url.to_string path) (App.routes app))
