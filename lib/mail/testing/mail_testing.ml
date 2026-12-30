let with_capture ~capacity run =
  if capacity < 1 || capacity > 8 then Error `Invalid_capacity else
  let mutex = Mutex.create () in
  let live = ref true and captured = ref [] in
  let sender = Mail_capability.issue (fun message -> Mutex.protect mutex (fun () ->
    if not !live then Error Mail_capability.Closed
    else if List.compare_length_with !captured capacity >= 0 then Error Full
    else (captured := Mail_capability.wire message :: !captured; Ok ()))) in
  let result = Fun.protect ~finally:(fun () -> Mutex.protect mutex (fun () -> live := false))
    (fun () -> run sender) in
  Ok (result, List.rev !captured)

type assertion = Malformed | Subject_mismatch | Recipient_mismatch | Link_mismatch

(* Raised only inside this module and mapped to [Malformed]; no payload. *)
exception Invalid_message

(* Lines of a CRLF-terminated block, without their terminators. *)
let crlf_lines block =
  match List.rev (String.split_on_char '\n' block) with
  | "" :: lines -> List.rev_map (fun line ->
      if String.ends_with ~suffix:"\r" line then String.sub line 0 (String.length line - 1)
      else raise Invalid_message) lines
  | _ -> raise Invalid_message

(* No closure, so scans over large bodies allocate nothing per position. *)
let rec same text pattern i k =
  k = String.length pattern || (text.[i + k] = pattern.[k] && same text pattern i (k + 1))

let matches text pattern i =
  i + String.length pattern <= String.length text && same text pattern i 0

let find text pattern from =
  let rec at i =
    if i + String.length pattern > String.length text then None
    else if matches text pattern i then Some i else at (i + 1) in
  at from

(* Split an entity into unfolded headers, with lowercase names, and its body. *)
let entity text =
  let stop = match find text "\r\n\r\n" 0 with Some stop -> stop | None -> raise Invalid_message in
  let body = String.sub text (stop + 4) (String.length text - stop - 4) in
  let rec unfold acc = function
    | [] -> List.rev acc
    | line :: rest when String.starts_with ~prefix:" " line ->
        (match acc with
         | (name, value) :: earlier -> unfold ((name, value ^ line) :: earlier) rest
         | [] -> raise Invalid_message)
    | line :: rest ->
        match find line ": " 0 with
        | Some colon when colon > 0 && not (String.contains (String.sub line 0 colon) ' ') ->
            let name = String.lowercase_ascii (String.sub line 0 colon) in
            unfold ((name, String.sub line (colon + 2) (String.length line - colon - 2)) :: acc) rest
        | Some _ | None -> raise Invalid_message in
  let headers = unfold [] (crlf_lines (String.sub text 0 stop ^ "\r\n")) in
  (* The framework never repeats a header. *)
  let names = List.map fst headers in
  if List.length (List.sort_uniq String.compare names) <> List.length names then raise Invalid_message;
  headers, body

let header name headers = List.assoc_opt name headers

let media value = String.trim (List.hd (String.split_on_char ';' value)) |> String.lowercase_ascii

let boundary content =
  let marker = "boundary=\"" in
  match find content marker 0 with
  | None -> raise Invalid_message
  | Some start ->
      let first = start + String.length marker in
      match String.index_from_opt content first '"' with
      | Some stop when stop > first -> String.sub content first (stop - first)
      | Some _ | None -> raise Invalid_message

(* The sections between delimiter lines. Text before the first delimiter
   must be empty and nothing but empty lines may follow the closing one. *)
let sections delimiter lines =
  let close = delimiter ^ "--" in
  let rec preamble = function
    | "" :: rest -> preamble rest
    | line :: rest when line = delimiter -> collect [] [] rest
    | _ -> raise Invalid_message
  and collect current acc = function
    | [] -> raise Invalid_message
    | line :: rest when line = delimiter -> collect [] (List.rev current :: acc) rest
    | line :: rest when line = close ->
        if List.exists (( <> ) "") rest then raise Invalid_message;
        List.rev (List.rev current :: acc)
    | line :: rest -> collect (line :: current) acc rest in
  preamble lines

(* Body parts as (media type, decoded bytes), excluding attachments. The
   framework nests at most two multipart levels. *)
let rec parts depth (headers, body) =
  if depth > 2 then raise Invalid_message else
  let content = match header "content-type" headers with
    | Some content -> content | None -> raise Invalid_message in
  if String.starts_with ~prefix:"multipart/" (media content) then
    let lines = String.split_on_char '\n' body |> List.map (fun line ->
      if String.ends_with ~suffix:"\r" line then String.sub line 0 (String.length line - 1) else line) in
    sections ("--" ^ boundary content) lines |> List.concat_map (fun section ->
      parts (depth + 1) (entity (String.concat "\r\n" section ^ "\r\n")))
  else if Option.is_some (header "content-disposition" headers) then []
  else match header "content-transfer-encoding" headers with
    | Some encoding when String.lowercase_ascii encoding = "base64" ->
        let compact = String.concat "" (List.map String.trim (String.split_on_char '\n' body)) in
        (match Base64.decode compact with
         | Ok bytes -> [media content, bytes]
         | Error _ -> raise Invalid_message)
    | Some _ | None -> raise Invalid_message

let parsed message check =
  match
    let headers, body = entity message in
    check headers (parts 0 (headers, body))
  with
  | result -> result
  | exception Invalid_message -> Error Malformed

let decode_subject value =
  String.split_on_char ' ' value |> List.filter (( <> ) "") |> List.map (fun word ->
    let prefix = "=?UTF-8?B?" and suffix = "?=" in
    let outer = String.length prefix + String.length suffix in
    if String.length word > outer && String.starts_with ~prefix word && String.ends_with ~suffix word then
      match Base64.decode (String.sub word (String.length prefix) (String.length word - outer)) with
      | Ok text -> text
      | Error _ -> raise Invalid_message
    else raise Invalid_message)
  |> String.concat ""

let required name headers = match header name headers with
  | Some value -> value | None -> raise Invalid_message

let expect_subject message expected =
  parsed message (fun headers _ ->
    if decode_subject (required "subject" headers) = expected then Ok () else Error Subject_mismatch)

(* The facade keeps the local part and lowercases the domain. *)
let normalized value =
  match Framework_mail.mailbox value, String.index_opt value '@' with
  | Some _, Some at ->
      Some (String.sub value 0 at ^ String.lowercase_ascii (String.sub value at (String.length value - at)))
  | Some _, None | None, _ -> None

let expect_recipient message expected =
  parsed message (fun headers _ ->
    let recipients = String.split_on_char ',' (required "to" headers) |> List.map String.trim in
    match normalized expected with
    | Some wanted when List.mem wanted recipients -> Ok ()
    | Some _ | None -> Error Recipient_mismatch)

(* The path of a root-relative or absolute http(s) link: everything up to the
   query or fragment, with "/" for an empty absolute path. *)
let link_path link =
  let cut value =
    let stop = List.fold_left (fun stop c ->
      match String.index_opt value c with Some i when i < stop -> i | Some _ | None -> stop)
      (String.length value) ['?'; '#'] in
    String.sub value 0 stop in
  let absolute scheme =
    let rest = String.sub link (String.length scheme) (String.length link - String.length scheme) in
    match String.index_opt (cut rest) '/' with
    | Some slash -> Some (cut (String.sub rest slash (String.length rest - slash)))
    | None -> Some "/" in
  if String.starts_with ~prefix:"https://" link then absolute "https://"
  else if String.starts_with ~prefix:"http://" link then absolute "http://"
  else if String.starts_with ~prefix:"/" link && not (String.starts_with ~prefix:"//" link) then Some (cut link)
  else None

let terminator c = c = ' ' || c = '\t' || c = '\r' || c = '\n' || c = '"' || c = '\'' || c = '<' || c = '>'

(* Absolute URLs in text, from each scheme occurrence to a terminator. *)
let text_links text =
  let length = String.length text in
  let rec stop i = if i < length && not (terminator text.[i]) then stop (i + 1) else i in
  let rec scan i acc =
    if i >= length then acc
    else if matches text "https://" i || matches text "http://" i then
      let finish = stop i in
      scan finish (String.sub text i (finish - i) :: acc)
    else scan (i + 1) acc in
  scan 0 []

(* The bytes [first, stop) of [text] with each "&amp;" restored to "&", in
   one pass and linear space. *)
let unescape_amp text first stop =
  let buffer = Buffer.create (stop - first) in
  let rec copy i =
    if i < stop then
      if i + 5 <= stop && matches text "&amp;" i then (Buffer.add_char buffer '&'; copy (i + 5))
      else (Buffer.add_char buffer text.[i]; copy (i + 1)) in
  copy first;
  Buffer.contents buffer

(* Double-quoted href attribute values, with the escaped ampersand restored. *)
let href_links html =
  let marker = "href=\"" in
  let rec scan from acc =
    match find html marker from with
    | None -> acc
    | Some start ->
        let first = start + String.length marker in
        match String.index_from_opt html first '"' with
        | None -> raise Invalid_message
        | Some stop ->
            scan (stop + 1) (unescape_amp html first stop :: acc) in
  scan 0 []

let expect_link_path message expected =
  parsed message (fun _ bodies ->
    let links = List.concat_map (fun (kind, bytes) ->
      match kind with
      | "text/plain" -> text_links bytes
      | "text/html" -> href_links bytes @ text_links bytes
      | _ -> []) bodies in
    if List.exists (fun link -> link_path link = Some expected) links then Ok () else Error Link_mismatch)
