type error = { field : string; message : string }
type 'a decoder = string -> ('a, string) result
type 'a t = {
  fields : string list;
  parse : (string * string) list -> ('a, error list) result;
}

let string ?(min_length = 0) ~max_length value =
  if min_length < 0 || max_length < min_length then invalid_arg "invalid string limits";
  let length = String.length value in
  if length < min_length || length > max_length then Error "invalid length"
  else Ok value

let utf8_string ?(min_scalars=0) ~max_scalars ~max_bytes () =
  if min_scalars < 0 || max_scalars < min_scalars || max_bytes < min_scalars then
    invalid_arg "invalid Unicode string limits";
  fun value ->
    let length = String.length value in
    let rec scan offset count =
      if offset = length then
        if count >= min_scalars then Ok value else Error "invalid length"
      else if count = max_scalars then Error "invalid length"
      else
        let decoded = String.get_utf_8_uchar value offset in
        if Uchar.utf_decode_is_valid decoded then scan (offset + Uchar.utf_decode_length decoded) (count + 1)
        else Error "invalid UTF-8" in
    if length > max_bytes then Error "invalid length" else scan 0 0

module Choice_map = Map.Make(String)
type 'a choices = 'a Choice_map.t

let choices entries =
  let invalid () = invalid_arg "invalid choice declaration" in
  if entries = [] || List.compare_length_with entries 256 > 0 then invalid ();
  List.fold_left (fun values (key, value) ->
    if key = "" || String.length key > 256 || not (String.is_valid_utf_8 key) ||
       Choice_map.mem key values then invalid ();
    Choice_map.add key value values) Choice_map.empty entries

let choice values key =
  if String.length key > 256 then Error "invalid choice"
  else Option.to_result ~none:"invalid choice" (Choice_map.find_opt key values)

let integer ~min ~max value =
  if min > max then invalid_arg "invalid integer limits";
  let length = String.length value in
  let first = if length > 0 && value.[0] = '-' then 1 else 0 in
  let rec digits index =
    index = length ||
    (value.[index] >= '0' && value.[index] <= '9' && digits (index + 1)) in
  if length = first || not (digits first) then Error "expected a decimal integer"
  else match int_of_string_opt value with
    | Some number when number >= min && number <= max -> Ok number
    | _ -> Error "integer outside allowed range"

let field_error field message = Error [{ field; message }]
let valid_name name = if name = "" then invalid_arg "empty schema field"

let required name decoder =
  valid_name name;
  { fields = [name]; parse = fun values ->
      match List.assoc_opt name values with
      | None -> field_error name "required field"
      | Some value -> Result.map_error (fun message -> [{ field = name; message }]) (decoder value) }

let boolean = function
  | "1" -> Ok true
  | "0" -> Ok false
  | _ -> Error "expected 0 or 1"

let accepted name = required name (function
  | "yes" | "on" | "1" | "true" -> Ok ()
  | _ -> Error "acceptance required")

let declined name = required name (function
  | "no" | "off" | "0" | "false" -> Ok ()
  | _ -> Error "decline required")

let optional name decoder =
  valid_name name;
  { fields = [name]; parse = fun values ->
      match List.assoc_opt name values with
      | None -> Ok None
      | Some value -> decoder value |> Result.map Option.some
          |> Result.map_error (fun message -> [{ field = name; message }]) }

let map transform schema =
  { fields = schema.fields; parse = fun values -> Result.map transform (schema.parse values) }

let map2 transform left right =
  List.iter (fun field -> if List.mem field right.fields then
    invalid_arg ("duplicate schema field: " ^ field)) left.fields;
  { fields = left.fields @ right.fields; parse = fun values ->
      match left.parse values, right.parse values with
      | Ok a, Ok b -> Ok (transform a b)
      | Error a, Error b -> Error (a @ b)
      | Error errors, Ok _ | Ok _, Error errors -> Error errors }

let confirmed ?confirmation name decoder =
  let other = Option.value confirmation ~default:(name ^ "_confirmation") in
  let raw field = required field Result.ok in
  let pair = map2 (fun value repeated -> value, repeated) (raw name) (raw other) in
  { pair with parse = fun fields ->
      Result.bind (pair.parse fields) (fun (value, repeated) ->
        if String.equal value repeated then
          Result.map_error (fun message -> [{field=name; message}]) (decoder value)
        else field_error other "confirmation mismatch") }

let declares_field schema name = List.mem name schema.fields
let field_names schema = schema.fields

let refine_field ~field ~message refine schema =
  if not (declares_field schema field) then invalid_arg "undeclared validation field";
  {fields=schema.fields; parse=(fun fields -> Result.bind (schema.parse fields) (fun value ->
    match refine value with Some result -> Ok result | None -> field_error field message))}

let decode schema values =
  let _, errors = List.fold_left (fun (seen, errors) (field, _) ->
    let message =
      if List.mem field seen then Some "duplicate field"
      else if not (List.mem field schema.fields) then Some "unknown field"
      else None in
    field :: seen, match message with
    | None -> errors
    | Some message -> { field; message } :: errors) ([], []) values in
  match errors with [] -> schema.parse values | _ -> Error (List.rev errors)
