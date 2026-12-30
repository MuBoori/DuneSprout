type t = string

let to_string id = id
let log_field id = "trace_id", id

module Adapter = struct
  let of_storage id =
    if String.length id = 32 &&
       String.for_all (function '0' .. '9' | 'a' .. 'f' -> true | _ -> false) id &&
       String.exists (fun c -> c <> '0') id
    then Some id else None

  let of_bytes bytes =
    if String.length bytes <> 16 then None else
    let hex = "0123456789abcdef" in
    let encoded = String.init 32 (fun position ->
      let byte = Char.code bytes.[position / 2] in
      hex.[if position mod 2 = 0 then byte lsr 4 else byte land 15]) in
    of_storage encoded
end
