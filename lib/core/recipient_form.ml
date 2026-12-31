let max_fields = 3
let max_name_bytes = 32
let max_value_bytes = 64
let max_body_bytes = 4096
let csrf_field = "_token"

type name_error = Too_many_fields | Invalid_name | Reserved_name | Duplicate_name

let valid name =
  String.length name > 0 && String.length name <= max_name_bytes &&
  String.for_all (function 'a'..'z' | '_' -> true | _ -> false) name

let check ~max_fields names =
  if List.compare_length_with names max_fields > 0 then Error Too_many_fields
  else if List.mem csrf_field names then Error Reserved_name
  else if not (List.for_all valid names) then Error Invalid_name
  else if List.length (List.sort_uniq String.compare names) <> List.length names then Error Duplicate_name
  else Ok ()

let check_names names = check ~max_fields names

module Extended = struct
  let max_fields = 8
  let max_value_bytes = 256
  let max_total_value_bytes = 2048
  let max_body_bytes = 8192

  type t = (string * int) list
  type error = Name of name_error | Invalid_size

  let declare fields =
    if List.compare_length_with fields max_fields > 0 then Error (Name Too_many_fields)
    else match check ~max_fields (List.map fst fields) with
      | Error error -> Error (Name error)
      | Ok () ->
          if List.exists (fun (_,size) -> size < 0 || size > max_value_bytes) fields
          then Error Invalid_size else Ok fields

  let names (fields : t) = List.map fst fields

  let accepts fields values =
    let rec loop seen remaining = function
      | [] -> true
      | (name,value)::rest ->
          match List.assoc_opt name fields with
          | None -> false
          | Some limit ->
              let bytes = String.length value in
              bytes <= limit && bytes <= remaining && not (List.mem name seen)
              && String.is_valid_utf_8 value && loop (name::seen) (remaining - bytes) rest
    in loop [] max_total_value_bytes values
end
