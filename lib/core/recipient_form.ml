let max_fields = 3
let max_name_bytes = 32
let max_value_bytes = 64
let max_body_bytes = 4096
let csrf_field = "_token"

type name_error = Too_many_fields | Invalid_name | Reserved_name | Duplicate_name

let valid name =
  String.length name > 0 && String.length name <= max_name_bytes &&
  String.for_all (function 'a'..'z' | '_' -> true | _ -> false) name

let check_names names =
  if List.compare_length_with names max_fields > 0 then Error Too_many_fields
  else if List.mem csrf_field names then Error Reserved_name
  else if not (List.for_all valid names) then Error Invalid_name
  else if List.length (List.sort_uniq String.compare names) <> List.length names then Error Duplicate_name
  else Ok ()
