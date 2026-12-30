type t = string
type key = string

let maximum_bytes = 65535
let key_max_bytes = 4096
let limits = Framework_core.Structured_json.limits ~bytes:maximum_bytes ()
let no_nul text = not (String.contains text '\000')

(* PostgreSQL renders JSONB numbers as decimals. Bound both sides of the
   decimal point before serialization, including exponent expansion. *)
let number text =
  let length = String.length text in
  let exponent_at =
    match String.index_opt text 'e' with
    | Some i -> Some i
    | None -> String.index_opt text 'E' in
  let mantissa_end = Option.value ~default:length exponent_at in
  let exponent = match exponent_at with
    | None -> Some 0
    | Some i -> int_of_string_opt (String.sub text (i+1) (length-i-1)) in
  let integer_start = if text.[0] = '-' then 1 else 0 in
  let integer_end = Option.value ~default:mantissa_end (String.index_opt text '.') in
  let integer_digits = integer_end - integer_start in
  let fractional_digits = if integer_end = mantissa_end then 0 else mantissa_end - integer_end - 1 in
  match exponent with
  | Some e when e >= -1024 && e <= 1024 ->
      integer_digits + e <= 1024 && fractional_digits - e <= 1024
  | _ -> false

let of_string text =
  if String.starts_with ~prefix:"\239\187\191" text then Error Error.Invalid_data else
  match Framework_core.Structured_json.validate ~limits ~string:no_nul ~number text with
  | Ok () -> Ok text
  | Error _ -> Error Error.Invalid_data
let to_string value = value
let key_of_string text =
  if String.length text <= key_max_bytes && no_nul text && String.is_valid_utf_8 text
  then Ok text else Error Error.Invalid_data
let key_to_string key = key
