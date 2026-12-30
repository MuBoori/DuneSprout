type error = [ `Bad_request | `Unsupported_version ]

let token_char = function
  | 'a' .. 'z' | 'A' .. 'Z' | '0' .. '9'
  | '!' | '#' | '$' | '%' | '&' | '\'' | '*' | '+' | '-' | '.' | '^' | '_' | '`' | '|' | '~' -> true
  | _ -> false

let ows = function ' ' | '\t' -> true | _ -> false
let value_char c = c = '\t' || (Char.code c >= 32 && Char.code c <> 127)

let rec valid_until predicate line index limit =
  index = limit || (predicate line.[index] && valid_until predicate line (index + 1) limit)

let rec first_non_ows line index limit =
  if index < limit && ows line.[index] then first_non_ows line (index + 1) limit else index

let rec past_last_non_ows line first limit =
  if limit > first && ows line.[limit - 1] then past_last_non_ows line first (limit - 1) else limit

let rec parse_fields reversed = function
  | [] -> Ok (List.rev reversed)
  | line :: rest ->
      match String.index_opt line ':' with
      | None | Some 0 -> Error `Bad_request
      | Some split ->
          let length = String.length line in
          if not (valid_until token_char line 0 split && valid_until value_char line (split + 1) length)
          then Error `Bad_request
          else
            let name = String.lowercase_ascii (String.sub line 0 split) in
            let first = first_non_ows line (split + 1) length in
            let last = past_last_non_ows line first length in
            let value = String.sub line first (last - first) in
            parse_fields ((name, value) :: reversed) rest

let parse_fields_and_request = function
  | [] -> Error `Bad_request
  | request_line :: lines ->
      match String.split_on_char ' ' request_line with
      | [meth; resource; version] when meth <> "" && String.for_all token_char meth &&
          resource <> "" && String.for_all (fun c -> Char.code c > 32 && Char.code c < 127) resource ->
          if version <> "HTTP/1.1" then
            if String.length version = 8 && String.starts_with ~prefix:"HTTP/" version &&
               version.[5] >= '0' && version.[5] <= '9' && version.[6] = '.' &&
               version.[7] >= '0' && version.[7] <= '9'
            then Error `Unsupported_version else Error `Bad_request
          else
            (match parse_fields [] lines with
             | Error reason -> Error reason
             | Ok headers -> Ok (Cohttp.Code.method_of_string meth, resource, headers))
      | _ -> Error `Bad_request

let parse lines =
  Result.map (fun (meth, resource, headers) ->
    { Cohttp.Request.meth; resource; version = `HTTP_1_1;
      headers = Cohttp.Header.of_list headers }, headers) (parse_fields_and_request lines)

type framing = No_body | Fixed of int | Chunked
type rejection = [ error | `Expectation_failed | `Too_large ]
type field = Absent | One of string | Multiple

let add value = function Absent -> One value | One _ | Multiple -> Multiple

let parse_framed ~host ~allow_default_host ~max_body_bytes lines =
  match parse_fields_and_request lines with
  | Error reason -> Error (reason :> rejection)
  | Ok (meth, resource, headers) ->
      let rec scan authority expects body_length transfer = function
        | ("host", value) :: rest -> scan (add value authority) expects body_length transfer rest
        | ("expect", _) :: rest -> scan authority true body_length transfer rest
        | ("content-length", value) :: rest -> scan authority expects (add value body_length) transfer rest
        | ("transfer-encoding", value) :: rest -> scan authority expects body_length (add value transfer) rest
        | _ :: rest -> scan authority expects body_length transfer rest
        | [] ->
            match authority with
            | One value when value = host || (allow_default_host && value = "127.0.0.1") ->
                if expects then Error `Expectation_failed
                else
                  (match body_length, transfer with
                   | Absent, Absent -> Ok No_body
                   | One value, Absent ->
                       if value = "" || not (String.for_all (function '0' .. '9' -> true | _ -> false) value)
                       then Error `Bad_request
                       else (match int_of_string_opt value with
                             | Some length when length <= max_body_bytes -> Ok (Fixed length)
                             | _ -> Error `Too_large)
                   | Absent, One value when String.lowercase_ascii (String.trim value) = "chunked" ->
                       Ok Chunked
                   | _ -> Error `Bad_request)
            | _ -> Error `Bad_request in
      match scan Absent false Absent Absent headers with
      | Error reason -> Error reason
      | Ok framing -> Ok (Cohttp.Code.string_of_method meth, resource, headers, framing)

let is_head_line line = String.starts_with ~prefix:"HEAD " line
