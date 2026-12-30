type t = string
let max_bytes = 1536
let sextet = function
  | 'A'..'Z' as c -> Char.code c - 65
  | 'a'..'z' as c -> Char.code c - 97 + 26
  | '0'..'9' as c -> Char.code c - 48 + 52
  | '-' -> 62 | '_' -> 63 | _ -> -1

let of_string wire =
  let length = String.length wire in
  if length = 0 || length > max_bytes || not (String.for_all (fun c -> sextet c >= 0) wire)
  then Error "invalid cursor" else
  let tail = sextet wire.[length-1] in
  match length mod 4 with
  | 0 -> Ok wire
  | 2 when tail land 15 = 0 -> Ok wire
  | 3 when tail land 3 = 0 -> Ok wire
  | _ -> Error "invalid cursor"
let to_string t = t
