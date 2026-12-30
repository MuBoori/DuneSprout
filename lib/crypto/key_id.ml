type t = string

let valid_char = function
  | 'a'..'z' | '0'..'9' | '_' | '-' -> true
  | _ -> false

let make id =
  let length = String.length id in
  if length >= 1 && length <= 32 && String.for_all valid_char id then Ok id
  else Error Error.Invalid_input

let to_string id = id
