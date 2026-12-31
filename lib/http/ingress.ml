type listener_origin = Browser_origin.t
let loopback_origin = Browser_origin.loopback

type transport = Unbound | Connected | Bound of listener_origin

module Multipart = Framework_core.Multipart
type body =
  | Buffered of string
  | Streamed_multipart of Multipart.policy * (string * Multipart.upload, Multipart.error) result

type t = { meth : string; target : string; headers : (string * string) list;
           body : body; peer : Eio.Net.Sockaddr.stream; transport : transport }
let make ~meth ~target ~headers ~body ~peer =
  { meth; target; headers; body = Buffered body; peer; transport = Unbound }
let make_connected ~meth ~target ~headers ~body ~peer =
  { meth; target; headers; body = Buffered body; peer; transport = Connected }
let make_bound ~origin ~meth ~target ~headers ~body ~peer =
  { meth; target; headers; body = Buffered body; peer; transport = Bound origin }
let bound_origin request = match request.transport with Bound origin -> Some origin | Connected | Unbound -> None
let connected_peer request = match request.transport with Bound _ | Connected -> Some request.peer | Unbound -> None
let origin_name = Browser_origin.name
let meth request = request.meth
let target request = request.target
let request_query request =
  String.index_opt request.target '?' |> Option.map (fun index ->
    String.sub request.target (index + 1) (String.length request.target - index - 1))
let peer request = request.peer

let decode_component value =
  let hex = function
    | '0' .. '9' as c -> Some (Char.code c - 48)
    | 'a' .. 'f' as c -> Some (Char.code c - 87)
    | 'A' .. 'F' as c -> Some (Char.code c - 55)
    | _ -> None in
  let buffer = Buffer.create (String.length value) in
  let rec loop index =
    if index = String.length value then Ok (Buffer.contents buffer)
    else match value.[index] with
      | '+' -> Buffer.add_char buffer ' '; loop (index + 1)
      | '%' when index + 2 < String.length value ->
          (match hex value.[index + 1], hex value.[index + 2] with
           | Some a, Some b -> Buffer.add_char buffer (Char.chr (a * 16 + b)); loop (index + 3)
           | _ -> Error "malformed percent encoding")
      | '%' -> Error "malformed percent encoding"
      | c -> Buffer.add_char buffer c; loop (index + 1) in
  loop 0

type cookie_field = Absent | One of string | Multiple
type form_error = Over_limit | Bad_media | Malformed | Too_many_fields

let field name headers =
  List.fold_left (fun state (key, value) ->
    if String.lowercase_ascii key <> name then state else
      match state with Absent -> One value | One _ | Multiple -> Multiple) Absent headers

let matching_origin request =
  match bound_origin request, field "origin" request.headers with
  | Some expected, One value -> String.equal value (origin_name expected)
  | _ -> false

let make_bound_multipart ~origin ~meth ~target ~headers ~peer ~policy ~read =
  let head = make_bound ~origin ~meth ~target ~headers ~peer ~body:"" in
  let parsed =
    match field "content-type" headers, field "content-encoding" headers with
    | One content_type, Absent when meth = "POST" && matching_origin head ->
        let decoder = Multipart.Stream.create policy ~content_type in
        read (Multipart.Stream.feed decoder);
        Multipart.Stream.finish decoder
    | _ ->
        read ignore;
        Error Multipart.Bad_media in
  {head with body = Streamed_multipart (policy, parsed)}

let decode_form ~max_bytes ~max_fields body =
  if String.length body > max_bytes then Error Over_limit
  else if body = "" then Ok []
  else if String.fold_left (fun count c -> if c = '&' then count + 1 else count) 1 body > max_fields then
    Error Too_many_fields
  else
    List.fold_left (fun state pair -> Result.bind state (fun values ->
      let key, value = match String.index_opt pair '=' with
        | None -> pair, ""
        | Some index -> String.sub pair 0 index, String.sub pair (index + 1) (String.length pair - index - 1) in
      Result.bind (decode_component key) (fun key ->
        Result.map (fun value -> (key, value) :: values) (decode_component value))))
      (Ok []) (String.split_on_char '&' body) |> Result.map List.rev |> Result.map_error (fun _ -> Malformed)

let media_type = "application/x-www-form-urlencoded"

let form request =
  match field "content-type" request.headers, request.body with
  | One value, Buffered body
    when String.lowercase_ascii (String.trim (List.hd (String.split_on_char ';' value))) = media_type ->
      decode_form ~max_bytes:65536 ~max_fields:64 body |> Result.map_error (function
        | Over_limit -> "form body too large" | Too_many_fields -> "too many form fields"
        | Malformed -> "malformed percent encoding" | Bad_media -> "expected application/x-www-form-urlencoded")
  | _ -> Error "expected application/x-www-form-urlencoded"

module Accept = struct
  exception Invalid

  let max_bytes = 4096
  let max_members = 32
  let max_parameters = 8

  let bounded fields =
    let rec total remaining count = function
      | [] -> true
      | field :: rest ->
          let bytes = String.length field + (if count = 0 then 0 else 1) in
          count < max_members && bytes <= remaining && total (remaining - bytes) (count + 1) rest in
    total max_bytes 0 fields

  let quality value =
    let len = String.length value in
    let digit c = c >= '0' && c <= '9' in
    if len = 0 || len > 5 || (value.[0] <> '0' && value.[0] <> '1') ||
       (len > 1 && value.[1] <> '.') then raise Invalid;
    let fractional = ref 0 in
    for i = 2 to len - 1 do
      let c = value.[i] in
      if not (digit c) || (value.[0] = '1' && c <> '0') then raise Invalid;
      let unit = match i with 2 -> 100 | 3 -> 10 | _ -> 1 in
      fractional := !fractional + (Char.code c - Char.code '0') * unit
    done;
    if value.[0] = '1' then 1000 else !fractional

  let profile_list value =
    let alpha c = (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') in
    let scheme c = alpha c || (c >= '0' && c <= '9') || List.mem c ['+'; '-'; '.'] in
    let uri term =
      match String.index_opt term ':' with
      | Some i when i > 0 && i + 1 < String.length term ->
          alpha term.[0] && String.for_all scheme (String.sub term 0 i) &&
          String.for_all (fun c -> c > ' ' && c < '\127' && not (List.mem c ['"'; '<'; '>'; '\\'])) term
      | _ -> false in
    List.for_all uri (String.split_on_char ' ' value)

  type offer = Json_api | Fault of Http_error.representation

  let media = function
    | Json_api -> "application", "vnd.api+json"
    | Fault Plain -> "text", "plain"
    | Fault Html -> "text", "html"
    | Fault Json -> "application", "json"
    | Fault Problem_json -> "application", "problem+json"

  let parse offer source =
    let offered_type,offered_subtype = media offer in
    let json_api = offer = Json_api in
    let allow_wildcard = json_api || offer = Fault Plain in
    let utf8 = offer = Fault Plain || offer = Fault Html in
    let index = ref 0 and length = String.length source in
    let peek () = if !index = length then None else Some source.[!index] in
    let take expected = if peek () = Some expected then incr index else raise Invalid in
    let skip predicate =
      while !index < length && predicate source.[!index] do incr index done in
    let space () = skip (function ' ' | '\t' -> true | _ -> false) in
    let token () =
      let start = !index in
      skip Request_head.token_char;
      if start = !index then raise Invalid;
      String.sub source start (!index - start) in
    let quoted () =
      take '"';
      let result = Buffer.create 16 in
      let quoted_byte c = c = '\t' || (c >= ' ' && c <> '\127') in
      let rec copy () = match peek () with
        | Some '"' -> incr index; Buffer.contents result
        | Some '\\' ->
            incr index;
            (match peek () with
             | Some c when quoted_byte c -> Buffer.add_char result c; incr index; copy ()
             | _ -> raise Invalid)
        | Some c when quoted_byte c -> Buffer.add_char result c; incr index; copy ()
        | _ -> raise Invalid in
      copy () in
    let explicit = ref false and supported = ref false in
    let best = ref (-1, 0) in
    let member () =
      let lower_token () = String.lowercase_ascii (token ()) in
      let typ = lower_token () in
      take '/';
      let subtype = lower_token () in
      let exact = typ = offered_type && subtype = offered_subtype in
      if exact then explicit := true;
      if typ = "*" && subtype <> "*" then raise Invalid;
      let rec params remaining seen specificity weight =
        space ();
        match peek () with
        | Some ';' when remaining > 0 && Option.is_none weight ->
            incr index;
            space ();
            (match peek () with
             | None | Some (';' | ',') -> params (remaining - 1) seen specificity weight
             | _ ->
                 let name = lower_token () in
                 if List.mem name seen then raise Invalid;
                 take '=';
                 let is_quoted = peek () = Some '"' in
                 let value = if is_quoted then quoted () else token () in
                 let remaining = remaining - 1 and seen = name :: seen in
                 if name = "q" then (
                   if is_quoted then raise Invalid;
                   params remaining seen specificity (Some (quality value)))
                 else
                   let specificity =
                     if not exact || specificity < 0 then -1
                     else if json_api && name = "profile" && is_quoted && profile_list value then specificity
                     else if utf8 && name = "charset" && String.lowercase_ascii value = "utf-8" then 1
                     else -1 in
                   params remaining seen specificity weight)
        | None | Some ',' -> specificity, Option.value ~default:1000 weight
        | _ -> raise Invalid in
      let specificity,weight = params max_parameters [] 0 None in
      if specificity >= 0 then (
        if exact then supported := true;
        let rank =
          if exact then 2 + specificity
          else if allow_wildcard && typ = offered_type && subtype = "*" then 1
          else if allow_wildcard && typ = "*" && subtype = "*" then 0
          else -1 in
        if rank >= 0 then
          (* A conflicting exact exclusion does not opt an error into that format. *)
          if not json_api && rank >= 2 && rank = fst !best && (weight = 0 || snd !best = 0) then
            best := (rank,0)
          else best := max !best (rank,weight)) in
    let rec members remaining =
      if remaining = 0 then raise Invalid;
      space ();
      match peek () with
      | None -> ()
      | Some ',' -> incr index; members (remaining - 1)
      | Some _ ->
          member ();
          match peek () with
          | None -> ()
          | Some ',' -> incr index; members (remaining - 1)
          | _ -> raise Invalid in
    members max_members;
    if json_api && !explicit && not !supported then 0 else snd !best

  let json_api = function
    | [] -> true
    | fields when bounded fields -> (try parse Json_api (String.concat "," fields) > 0 with Invalid -> false)
    | _ -> false

  let error_media = function
    | [] -> Http_error.Plain
    | fields when bounded fields ->
        let source = String.concat "," fields in
        let select ((_,best_weight) as best) offer =
          let weight = parse (Fault offer) source in
          if weight > best_weight then offer,weight else best in
        (try fst (List.fold_left select (Http_error.Plain,0) [Problem_json; Json; Html; Plain])
         with Invalid -> Plain)
    | _ -> Plain
end

let field_values name request =
  List.filter_map (fun (key, value) -> if key = name then Some value else None) request.headers

let accepts_json_api request = Accept.json_api (field_values "accept" request)
let error_media request = Accept.error_media (field_values "accept" request)

let asset_not_modified request ~tag =
  let max_bytes = 4096 and max_members = 32 in
  let exception Invalid in
  let rec bounded remaining = function
    | [] -> true
    | value :: rest ->
        let bytes = String.length value + (if rest = [] then 0 else 1) in
        bytes <= remaining && bounded (remaining - bytes) rest in
  let fields = field_values "if-none-match" request in
  if fields = [] || not (bounded max_bytes fields) then false
  else
    let value = String.concat "," fields in
    let length = String.length value and index = ref 0 in
    let has c = !index < length && value.[!index] = c in
    let take c = if has c then incr index else raise Invalid in
    let ows () = while has ' ' || has '\t' do incr index done in
    let tag_byte c = c = '!' || (c >= '#' && c <= '~') || c >= '\128' in
    let entity_tag () =
      if has 'W' then (incr index; take '/');
      take '"';
      let start = !index in
      while !index < length && tag_byte value.[!index] do incr index done;
      let matched = !index - start = String.length tag &&
        String.sub value start (!index - start) = tag in
      take '"';
      matched in
    let rec members remaining matched =
      if remaining = 0 then raise Invalid;
      ows ();
      if !index = length then matched
      else if has ',' then (incr index; members (remaining - 1) matched)
      else
        let matched = entity_tag () || matched in
        ows ();
        if !index = length then matched
        else (take ','; members (remaining - 1) matched) in
    try
      ows ();
      if has '*' then (incr index; ows (); !index = length)
      else members max_members false
    with Invalid -> false

type browser_method = Read_get | Same_origin_post | Other
type browser_fields = {
  profile : Browser_origin.profile;
  browser_method : browser_method;
  peer : Eio.Net.Sockaddr.stream;
  cookie : cookie_field;
  media : cookie_field;
  content_encoding : cookie_field;
  language : string option;
  query : string option;
  json_api_preferences : string list option;
  body : body;
  mutable consumed : bool;
}

type browser_input = { scope : Scope.t; mutable fields : browser_fields option }

let language_header (request : t) =
  match field "accept-language" request.headers with
  | One value when String.length value <= 256 -> Some value
  | _ -> None

let language_preferences request =
  let fields = List.filter_map (fun (name,value) ->
    if String.lowercase_ascii name = "accept-language" then Some value else None) request.headers in
  Framework_core.Language_preferences.of_fields fields

let admitted_listener scope request =
  match request.transport with
  | Bound origin when Reply.admits_listener scope origin -> Some origin
  | Bound _ | Connected | Unbound -> None

let with_browser_input ?(json_api=false) scope (request : t) fn =
  let profile = match admitted_listener scope request with
    | Some origin -> Browser_origin.profile origin
    | None -> raise Scope.Invalid_scope in
  let browser_method = match request.meth with
    | "GET" -> Read_get | "POST" when matching_origin request -> Same_origin_post | _ -> Other in
  let language = language_header request in
  let fields = { profile; browser_method; peer = request.peer; cookie = field "cookie" request.headers; language;
    media = field "content-type" request.headers;
    content_encoding = field "content-encoding" request.headers; query = request_query request;
    json_api_preferences = (if json_api then Some (field_values "accept" request) else None);
    body = request.body; consumed = false } in
  let input = { scope; fields = Some fields } in
  Fun.protect (fun () -> fn input) ~finally:(fun () -> input.fields <- None)

let active input =
  Reply.check_browser_entry input.scope;
  match input.fields with None -> raise Scope.Invalid_scope | Some fields -> fields

let browser_method input = (active input).browser_method
let browser_profile input = (active input).profile
let read_query input =
  let fields = active input in
  match fields.browser_method with Read_get -> fields.query | _ -> raise Scope.Invalid_scope
let json_api_acceptable input = Option.map Accept.json_api (active input).json_api_preferences
let cookie_field input = (active input).cookie
let direct_peer input = (active input).peer
let accept_language input = (active input).language

let strict_media expected = function
  | Absent | Multiple -> false
  | One value ->
      match String.split_on_char ';' (String.lowercase_ascii value) with
      | [media] -> media = expected
      | [media; parameter] -> String.trim media = expected && String.trim parameter = "charset=utf-8"
      | _ -> false

let consume input =
  let fields = active input in
  if fields.consumed then raise Scope.Invalid_scope;
  fields.consumed <- true;
  fields

let urlencoded input ~max_bytes ~max_fields =
  let fields = consume input in
  if max_bytes < 0 || max_bytes > 65536 || max_fields < 0 || max_fields > 64 then
    invalid_arg "invalid form limits";
  match fields.body with
  | Buffered body when strict_media media_type fields.media -> decode_form ~max_bytes ~max_fields body
  | _ -> Error Bad_media


module J = Framework_core.Structured_json
type json_error = Wrong_method | Wrong_media | Invalid_json of J.error
let json_media input = strict_media "application/json" (active input).media
let json input ~limits schema =
  let fields = consume input in
  if fields.browser_method <> Same_origin_post then Error Wrong_method
  else match fields.body with
    | Buffered body when strict_media "application/json" fields.media ->
        Result.map_error (fun e -> Invalid_json e) (J.decode ~limits schema body)
    | _ -> Error Wrong_media

type multipart_error = Multipart_wrong_method | Multipart_invalid of Multipart.error

let multipart input policy =
  let fields = consume input in
  if fields.browser_method <> Same_origin_post then Error Multipart_wrong_method else
  let parsed = match fields.body with
    | Streamed_multipart (registered, parsed) when registered = policy -> parsed
    | Streamed_multipart _ -> Error Multipart.Bad_media
    | Buffered body ->
        match fields.media, fields.content_encoding with
        | One content_type, Absent -> Multipart.decode policy ~content_type body
        | _ -> Error Multipart.Bad_media in
  Result.map_error (fun error -> Multipart_invalid error) parsed
