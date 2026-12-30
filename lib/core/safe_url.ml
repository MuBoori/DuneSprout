type t = string
let hex = function
  | '0' .. '9' as c -> Some (Char.code c - Char.code '0')
  | 'a' .. 'f' as c -> Some (Char.code c - Char.code 'a' + 10)
  | 'A' .. 'F' as c -> Some (Char.code c - Char.code 'A' + 10)
  | _ -> None

let of_string value =
  let length = String.length value in
  let rec valid index =
    if index = length then true
    else match value.[index] with
      | '\\' -> false
      | '%' when index + 2 < length ->
          (match hex value.[index + 1], hex value.[index + 2] with
          | Some a, Some b ->
              let code = a * 16 + b in
              code >= 32 && code <> 127 && code <> 37 && code <> 47 && code <> 92
              && valid (index + 3)
          | _ -> false)
      | '%' -> false
      | c -> Char.code c > 32 && Char.code c <> 127 && valid (index + 1) in
  if length = 0 || value.[0] <> '/' || (length > 1 && value.[1] = '/') || not (valid 0)
  then Error "expected an unambiguous local root-relative URL"
  else Ok value
let to_string value = value

let is_static_path path =
  let unreserved = function
    | 'a' .. 'z' | 'A' .. 'Z' | '0' .. '9' | '_' | '.' | '-' | '~' -> true
    | _ -> false in
  path = "/" ||
  (String.length path <= 256 &&
   match String.split_on_char '/' path with
   | "" :: segments -> List.for_all (fun segment ->
       segment <> "" && segment <> "." && segment <> ".." && String.for_all unreserved segment) segments
   | _ -> false)

let with_page base ~page ~per_page =
  if not (is_static_path base) then Error "expected a canonical local route path"
  else if page < 1 || per_page < 1 then Error "expected positive page and per_page"
  else Ok (Printf.sprintf "%s?page=%d&per_page=%d" base page per_page)

let with_cursor base cursor =
  if is_static_path base then Ok (base ^ "?cursor=" ^ Cursor_token.to_string cursor)
  else Error "expected a canonical local route path"
