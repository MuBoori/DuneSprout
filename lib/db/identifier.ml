type t = string
let make value =
  let initial = function 'a' .. 'z' | '_' -> true | _ -> false in
  let subsequent = function 'a' .. 'z' | '0' .. '9' | '_' -> true | _ -> false in
  if value = "" || String.length value > 63 || not (initial value.[0]) ||
     not (String.for_all subsequent value) then invalid_arg "invalid SQL identifier";
  value
let name value = value
let quoted value = "\"" ^ value ^ "\""
