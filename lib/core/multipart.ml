type format = Utf8_text
type error = Bad_media | Malformed | Invalid_token | Over_limit

type location = Request | Csrf | File of string
type reason =
  | Unsupported_media | Invalid_framing | Part_limit | Unknown_part | Body_limit
  | Missing_token | Duplicate_token | Invalid_token_part
  | Missing_file | Duplicate_file | Invalid_file_part | Invalid_filename
  | Invalid_file_media | Empty_file | Invalid_file_content | File_limit
type diagnostic = { location : location; reason : reason }

type policy = { field : string; format : format; max_bytes : int }
type upload = { filename : string; format : format; content : string }

let field policy = policy.field
let accept (policy : policy) = match policy.format with Utf8_text -> ".txt,text/plain"

let filename upload = upload.filename
let format (upload : upload) = upload.format
let content upload = upload.content
let size upload = String.length upload.content

let alpha = function 'a'..'z' -> true | _ -> false
let digit = function '0'..'9' -> true | _ -> false
let alphanumeric c = alpha c || digit c
let ascii_alphanumeric c = alphanumeric (Char.lowercase_ascii c)
let policy ~field ~format ~max_bytes =
  let length = String.length field in
  if length < 1 || length > 32 || not (alpha field.[0]) ||
     not (String.for_all (fun c -> alphanumeric c || c = '_') field) ||
     max_bytes < 1 || max_bytes > 65536 then None
  else Some {field;format;max_bytes}

let unquote parameter =
  let n = String.length parameter in
  if n >= 2 && parameter.[0] = '"' && parameter.[n - 1] = '"' then
    Some (String.sub parameter 1 (n - 2))
  else None

let parameter name raw =
  let raw = String.trim raw in
  let prefix = name ^ "=" in
  if String.starts_with ~prefix raw then
    Some (String.sub raw (String.length prefix) (String.length raw - String.length prefix))
  else None

let ( let* ) = Result.bind
let required reason = function Some value -> Ok value | None -> Error reason

let boundary header =
  if String.length header > 128 then Error Bad_media else
  match String.split_on_char ';' header with
  | [media; raw] when String.lowercase_ascii (String.trim media) = "multipart/form-data" ->
      let* raw = required Bad_media (parameter "boundary" raw) in
      let value = Option.value (unquote raw) ~default:raw in
      let len = String.length value in
      if len > 0 && len <= 70 &&
         String.for_all (fun c -> ascii_alphanumeric c || c = '-' || c = '_') value then Ok value
      else Error Bad_media
  | _ -> Error Bad_media

let disposition value =
  let quoted name raw = Option.bind (parameter name raw) unquote in
  match String.split_on_char ';' value with
  | [form; name] when String.lowercase_ascii (String.trim form) = "form-data" ->
      let* name = required Malformed (quoted "name" name) in
      Ok (name, None)
  | [form; name; file] when String.lowercase_ascii (String.trim form) = "form-data" ->
      let* name = required Malformed (quoted "name" name) in
      let* filename = required Malformed (quoted "filename" file) in
      Ok (name, Some filename)
  | _ -> Error Malformed

let valid_basename filename =
  let n = String.length filename in
  n >= 5 && n <= 64 && String.ends_with ~suffix:".txt" filename &&
  ascii_alphanumeric filename.[0] &&
  let stem = String.sub filename 0 (n - 4) in
  String.for_all (fun c -> ascii_alphanumeric c || c = '_' || c = '-') stem

let valid_text content =
  let n = String.length content in
  let rec check offset =
    if offset = n then true else
    let value = String.get_utf_8_uchar content offset in
    Uchar.utf_decode_is_valid value &&
    let cp = Uchar.to_int (Uchar.utf_decode_uchar value) in
    (cp = 9 || cp = 10 || cp = 13 || (cp >= 32 && (cp < 127 || cp > 159))) &&
    check (offset + Uchar.utf_decode_length value) in
  check 0

let coarse = function
  | Unsupported_media -> Bad_media
  | Body_limit | File_limit -> Over_limit
  | Missing_token | Duplicate_token | Invalid_token_part -> Invalid_token
  | Invalid_framing | Part_limit | Unknown_part | Missing_file | Duplicate_file
  | Invalid_file_part | Invalid_filename | Invalid_file_media | Empty_file | Invalid_file_content ->
      Malformed

module Stream = struct
  type headers = {
    line : Buffer.t;
    mutable cr : bool;
    mutable remaining : int;
    mutable disposition : (string * string option) option;
    mutable media : string option;
  }

  type part = {
    name : string;
    filename : string option;
    media : string option;
    content : Buffer.t option;
    limit : int;
    mutable length : int;
    mutable matched : int;
    mutable closing : bool;
  }

  type phase =
    | Opening of int | Headers of headers | Content of part | Ending of part
    | Failed of diagnostic | Finished

  type t = {
    policy : policy;
    opening : string;
    delimiter_length : int;
    between : string;
    closing : string;
    limit : int;
    mutable received : int;
    mutable parts : int;
    mutable token : string option;
    mutable file : upload option;
    mutable phase : phase;
  }

  let new_headers () =
    Headers {line=Buffer.create 64;cr=false;remaining=2;disposition=None;media=None}

  let create policy ~content_type =
    let opening, delimiter, phase = match boundary content_type with
      | Ok boundary -> "--" ^ boundary ^ "\r\n", "\r\n--" ^ boundary, Opening 0
      | Error _ -> "", "", Failed {location=Request;reason=Unsupported_media} in
    {policy;opening;delimiter_length=String.length delimiter;between=delimiter ^ "\r\n";
     closing=delimiter ^ "--\r\n";limit=min 65536 (policy.max_bytes + 2048);
     received=0;parts=0;token=None;file=None;phase}

  let fail stream reason = stream.phase <- Failed {location=Request;reason}

  let start_part stream (headers : headers) name filename =
    let media = headers.media in
    let limit, retain =
      if name = "_token" then
        64, (stream.token = None && filename = None && media = None)
      else
        stream.policy.max_bytes,
        (name = stream.policy.field && stream.file = None &&
         Option.exists valid_basename filename && media = Some "text/plain") in
    let content = if retain then Some (Buffer.create (min 4096 limit)) else None in
    stream.phase <- Content {name;filename;media;content;limit;length=0;matched=0;closing=false}

  let end_header_line stream headers =
    let line = Buffer.contents headers.line in
    Buffer.clear headers.line;
    headers.cr <- false;
    if line = "" then
      match headers.disposition with
      | Some (name, filename) -> start_part stream headers name filename
      | None -> fail stream Invalid_framing
    else if headers.remaining = 0 then fail stream Invalid_framing
    else
      match String.index_opt line ':' with
      | None -> fail stream Invalid_framing
      | Some split ->
          headers.remaining <- headers.remaining - 1;
          let name = String.lowercase_ascii (String.sub line 0 split) in
          let value = String.trim (String.sub line (split + 1) (String.length line - split - 1)) in
          match name, headers.disposition, headers.media with
          | "content-disposition", None, _ ->
              (match disposition value with
               | Ok parsed -> headers.disposition <- Some parsed
               | Error _ -> fail stream Invalid_framing)
          | "content-type", _, None -> headers.media <- Some (String.lowercase_ascii value)
          | _ -> fail stream Invalid_framing

  let saved part =
    match part.content with Some buffer -> Buffer.contents buffer | None -> assert false

  let confirm_part stream part =
    let issue location reason = Error {location;reason} in
    let file_issue = issue (File stream.policy.field) in
    if part.name = "_token" then
      if Option.is_some stream.token then issue Csrf Duplicate_token
      else if part.filename <> None || part.media <> None || part.length = 0 || part.length > 64
      then issue Csrf Invalid_token_part
      else (stream.token <- Some (saved part); Ok ())
    else if part.name <> stream.policy.field then issue Request Unknown_part
    else if Option.is_some stream.file then file_issue Duplicate_file
    else match part.filename with
      | None -> file_issue Invalid_file_part
      | Some "" when part.length = 0 -> file_issue Missing_file
      | Some filename when not (valid_basename filename) -> file_issue Invalid_filename
      | Some _ when part.media <> Some "text/plain" -> file_issue Invalid_file_media
      | Some _ when part.length > part.limit -> file_issue File_limit
      | Some _ when part.length = 0 -> file_issue Empty_file
      | Some filename ->
          let content = saved part in
          if valid_text content then (
            stream.file <- Some {filename;format=stream.policy.format;content};
            Ok ())
          else file_issue Invalid_file_content

  let continue stream part =
    match confirm_part stream part with
    | Error diagnostic -> stream.phase <- Failed diagnostic
    | Ok () ->
        stream.parts <- stream.parts + 1;
        if stream.parts = 2 then fail stream Part_limit else stream.phase <- new_headers ()

  let append_char part byte =
    part.length <- part.length + 1;
    if part.length <= part.limit then
      match part.content with None -> () | Some output -> Buffer.add_char output byte

  let append_run part source offset length =
    part.length <- part.length + length;
    if length > 0 && part.length <= part.limit then
      match part.content with
      | None -> () | Some output -> Buffer.add_substring output source offset length

  let content_byte stream part byte =
    if part.matched = stream.delimiter_length && byte = '-' then part.closing <- true;
    let pattern = if part.closing then stream.closing else stream.between in
    if byte = pattern.[part.matched] then (
      part.matched <- part.matched + 1;
      if part.matched = String.length pattern then
        if part.closing then stream.phase <- Ending part else continue stream part)
    else (
      (* The boundary alphabet contains no CR. A CR in a matched suffix is
         followed here by a mismatching byte, so it cannot start CRLF. *)
      append_run part pattern 0 part.matched;
      part.closing <- false;
      if byte = '\r' then part.matched <- 1
      else (part.matched <- 0; append_char part byte))

  let byte stream byte =
    match stream.phase with
    | Opening offset ->
        if byte <> stream.opening.[offset] then fail stream Invalid_framing
        else if offset + 1 = String.length stream.opening then stream.phase <- new_headers ()
        else stream.phase <- Opening (offset + 1)
    | Headers headers ->
        if headers.cr then
          if byte = '\n' then end_header_line stream headers else fail stream Invalid_framing
        else if byte = '\r' then headers.cr <- true
        else if byte < ' ' || byte > '~' || Buffer.length headers.line = 256 then fail stream Invalid_framing
        else Buffer.add_char headers.line byte
    | Content part -> content_byte stream part byte
    | Ending _ -> fail stream Invalid_framing
    | Failed _ | Finished -> ()

  let feed stream chunk =
    if stream.phase = Finished then invalid_arg "finished multipart decoder";
    let length = String.length chunk in
    if length > stream.limit - stream.received then (
      stream.received <- stream.limit;
      stream.token <- None;
      stream.file <- None;
      fail stream Body_limit)
    else (
      stream.received <- stream.received + length;
      let rec scan offset =
        if offset < length then
          match stream.phase with
          | Content part when part.matched = 0 ->
              (* Only CR can start a delimiter. Copy the preceding payload
                 directly from the current slice. *)
              (match String.index_from_opt chunk offset '\r' with
               | None -> append_run part chunk offset (length - offset)
               | Some ending ->
                   append_run part chunk offset (ending - offset);
                   part.matched <- 1;
                   scan (ending + 1))
          | Failed _ -> ()
          | _ -> byte stream chunk.[offset]; scan (offset + 1) in
      scan 0)

  let finish_detailed stream =
    let phase = stream.phase in
    stream.phase <- Finished;
    Fun.protect ~finally:(fun () -> stream.token <- None; stream.file <- None) (fun () ->
      match phase with
      | Finished -> invalid_arg "finished multipart decoder"
      | Failed diagnostic -> Error diagnostic
      | Opening _ | Headers _ | Content _ -> Error {location=Request;reason=Invalid_framing}
      | Ending part ->
          let* () = confirm_part stream part in
          match stream.token, stream.file with
          | None, _ -> Error {location=Csrf;reason=Missing_token}
          | Some _, None -> Error {location=File stream.policy.field;reason=Missing_file}
          | Some token, Some file -> Ok (token, file))

  let finish stream = Result.map_error (fun diagnostic -> coarse diagnostic.reason) (finish_detailed stream)
end

let decode_detailed policy ~content_type body =
  let stream = Stream.create policy ~content_type in
  Stream.feed stream body;
  Stream.finish_detailed stream

let decode policy ~content_type body =
  Result.map_error (fun diagnostic -> coarse diagnostic.reason) (decode_detailed policy ~content_type body)
