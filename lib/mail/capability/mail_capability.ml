type mailbox = string
type subject = string
type date = Ptime.t
type html = Framework_view.View.document
type attachment_kind = Binary | Pdf | Plain_text
type attachment = {name:string; kind:attachment_kind; bytes:string}
type message = string
type sender = Sender of (message -> (unit, delivery_error) result)
and delivery_error = Closed | Full | Unavailable | Outcome_unknown
type composition_error = Invalid_recipients | Invalid_text | Invalid_attachments | Output_limit

let issue f = Sender f
let send (Sender f) message = f message
let wire message = message

let alphanumeric = function 'a'..'z' | 'A'..'Z' | '0'..'9' -> true | _ -> false
let mailbox value =
  let atom word = word <> "" &&
    String.for_all (function '+' | '_' | '-' -> true | c -> alphanumeric c) word in
  let label = function
    | "" -> false
    | label ->
        let len = String.length label in
        len <= 63 && alphanumeric label.[0] && alphanumeric label.[len - 1] &&
        String.for_all (fun c -> c = '-' || alphanumeric c) label in
  if String.length value > 254 then None else
    match String.split_on_char '@' value with
    | [name;domain] when name <> "" && String.length name <= 64 && alphanumeric name.[0] &&
                         String.contains domain '.' && List.for_all atom (String.split_on_char '.' name) &&
                         List.for_all label (String.split_on_char '.' domain) ->
        Some (name ^ "@" ^ String.lowercase_ascii domain)
    | _ -> None

let subject value =
  if String.length value <= 256 && String.is_valid_utf_8 value &&
     String.exists (fun c -> c <> ' ') value &&
     String.for_all (fun c -> c >= ' ' && c <> '\127') value
  then Some value else None

let date ~unix_seconds =
  Option.bind (Ptime.of_float_s (Int64.to_float unix_seconds)) (fun date ->
    let year, _, _ = Ptime.to_date date in
    if year >= 1900 then Some date else None)

let html ~title blocks = Framework_view.View.page ~title blocks

let attachment ~name ~kind bytes =
  if String.length name <= 64 && name <> "" && alphanumeric name.[0] &&
     String.for_all (function '.' | '_' | '-' -> true | c -> alphanumeric c) name &&
     String.length bytes <= 131072 &&
     (kind <> Plain_text || String.is_valid_utf_8 bytes)
  then Some {name; kind; bytes} else None

let date_header date =
  let (year,month,day),((hour,minute,second),_) = Ptime.to_date_time date in
  let weekdays = [|"Sun";"Mon";"Tue";"Wed";"Thu";"Fri";"Sat"|] in
  let months = [|"Jan";"Feb";"Mar";"Apr";"May";"Jun";"Jul";"Aug";"Sep";"Oct";"Nov";"Dec"|] in
  Printf.sprintf "%s, %02d %s %04d %02d:%02d:%02d +0000"
    weekdays.(Ptime.weekday_num date) day months.(month - 1) year hour minute second

let subject_header value =
  let length = String.length value in
  let rec scalar_boundary first last =
    if last < length && Char.code value.[last] land 0xc0 = 0x80 && last > first
    then scalar_boundary first (last - 1) else last in
  let rec words first acc =
    if first = length then String.concat "\r\n " (List.rev acc)
    else
      let last = scalar_boundary first (min length (first + 42)) in
      let chunk = String.sub value first (last - first) in
      words last (("=?UTF-8?B?" ^ Base64.encode_exn chunk ^ "?=") :: acc) in
  words 0 []

let plain_text input =
  let length = String.length input in
  if length > 65536 || not (String.is_valid_utf_8 input) then None else
  let output = Buffer.create length in
  let rec copy i =
    if Buffer.length output > 65536 then None
    else if i = length then Some (Buffer.contents output)
    else match input.[i] with
      | '\r' when i + 1 < length && input.[i + 1] = '\n' ->
          Buffer.add_string output "\r\n"; copy (i + 2)
      | '\n' -> Buffer.add_string output "\r\n"; copy (i + 1)
      | '\t' -> Buffer.add_char output '\t'; copy (i + 1)
      | c when c >= ' ' && c <> '\127' -> Buffer.add_char output c; copy (i + 1)
      | _ -> None in
  copy 0

let distinct values = List.length values = List.length (List.sort_uniq String.compare values)
let document_limit = 573440

let compose ~from ~to_ ~date ~subject ?reply_to ~text ?html ?(attachments=[]) () =
  if to_ = [] || List.compare_length_with to_ 32 > 0 || not (distinct to_) then Error Invalid_recipients
  else if List.compare_length_with attachments 4 > 0 ||
          not (distinct (List.map (fun part -> String.lowercase_ascii part.name) attachments)) ||
          List.fold_left (fun size part -> size + String.length part.bytes) 0 attachments > 262144
  then Error Invalid_attachments
  else match plain_text text with
  | None -> Error Invalid_text
  | Some text ->
      let html = match html with
        | None -> Ok None
        | Some doc ->
            match Framework_view.View.render_bounded ~max_bytes:65536 doc with
            | None -> Error Output_limit
            | Some value when String.is_valid_utf_8 value -> Ok (Some value)
            | Some _ -> Error Invalid_text in
      Result.bind html (fun html ->
        let buffer = Buffer.create 1024 in
        let write = Buffer.add_string buffer in
        let line value = write value; write "\r\n" in
        let header name value = write name; write ": "; line value in
        let base64 bytes =
          let encoded = Base64.encode_exn bytes in
          let rec lines i =
            if i < String.length encoded then (
              let length = min 76 (String.length encoded - i) in
              Buffer.add_substring buffer encoded i length; write "\r\n";
              lines (i + length)) in lines 0 in
        let part content_type disposition bytes =
          header "Content-Type" content_type;
          Option.iter (header "Content-Disposition") disposition;
          header "Content-Transfer-Encoding" "base64";
          line ""; base64 bytes in
        let multipart kind boundary f =
          header "Content-Type" ("multipart/" ^ kind ^ "; boundary=\"" ^ boundary ^ "\"");
          line "";
          f (fun () -> line ("--" ^ boundary));
          line ("--" ^ boundary ^ "--") in
        let plain () = part "text/plain; charset=utf-8" None text in
        let body () = match html with
          | None -> plain ()
          | Some html -> multipart "alternative" "fw-alternative-v1" (fun begin_part ->
              begin_part (); plain ();
              begin_part (); part "text/html; charset=utf-8" None html) in
        header "From" from;
        header "To" (String.concat ",\r\n " to_);
        header "Date" (date_header date);
        header "Subject" (subject_header subject);
        Option.iter (header "Reply-To") reply_to;
        header "MIME-Version" "1.0";
        (match attachments with
         | [] -> body ()
         | attachments -> multipart "mixed" "fw-mixed-v1" (fun begin_part ->
             begin_part (); body ();
             List.iter (fun part_ ->
               begin_part ();
               let media = match part_.kind with
                 | Binary -> "application/octet-stream"
                 | Pdf -> "application/pdf"
                 | Plain_text -> "text/plain; charset=utf-8" in
               part media (Some ("attachment; filename=\"" ^ part_.name ^ "\"")) part_.bytes) attachments));
        if Buffer.length buffer > document_limit then Error Output_limit else Ok (Buffer.contents buffer))
