exception Limit
exception Malformed

let rec must_propagate = function
  | Eio.Cancel.Cancelled _ | Sys.Break | Stack_overflow | Out_of_memory -> true
  | Fun.Finally_raised failure -> must_propagate failure
  | Eio.Exn.Multiple failures -> List.exists (fun (failure,_) -> must_propagate failure) failures
  | _ -> false

let read ~limit flow =
  let bytes = Cstruct.create 4096 in
  let buffer = Buffer.create (min limit 4096) in
  let rec loop remaining =
    let target = Cstruct.sub bytes 0 (min (remaining + 1) (Cstruct.length bytes)) in
    match Eio.Flow.single_read flow target with
    | count when count > remaining -> raise Limit
    | count -> Buffer.add_string buffer (Cstruct.to_string ~len:count bytes); loop (remaining - count)
    | exception End_of_file -> Buffer.contents buffer in
  loop limit

let token value =
  let allowed = function
    | 'a' .. 'z' | 'A' .. 'Z' | '0' .. '9' | '!' | '#' | '$' | '%' | '&' | '\''
    | '*' | '+' | '-' | '.' | '^' | '_' | '`' | '|' | '~' -> true
    | _ -> false in
  value <> "" && String.for_all allowed value

let canonical_nat value =
  match int_of_string_opt value with
  | Some n when n >= 0 && string_of_int n = value -> n
  | _ -> raise Malformed

let split field value =
  match String.index_opt value field with
  | None -> raise Malformed
  | Some i -> String.sub value 0 i, String.sub value (i+1) (String.length value-i-1)

(* A bounded input can still have a deep nesting chain. Check outside strings
   before calling the JSON decoder. The decoder validates syntax. *)
let shallow_source input =
  let rec scan index depth quoted escaped =
    index = String.length input ||
    let next depth quoted escaped = scan (index + 1) depth quoted escaped in
    match input.[index] with
    | _ when escaped -> next depth quoted false
    | '\\' when quoted -> next depth quoted true
    | '"' -> next depth (not quoted) false
    | ('{' | '[') when not quoted -> depth < 32 && next (depth + 1) false false
    | ('}' | ']') when not quoted -> depth > 0 && next (depth - 1) false false
    | _ -> next depth quoted false in
  scan 0 0 false false

let rec normalized depth = function
  | _ when depth > 32 -> raise Malformed
  | `Assoc fields ->
      let fields = List.sort (fun (a,_) (b,_) -> String.compare a b) fields in
      let rec unique = function
        | [] | [_] -> ()
        | (a,_) :: ((b,_) :: _ as rest) when a <> b -> unique rest
        | _ -> raise Malformed in
      unique fields;
      `Assoc (List.map (fun (k,v) -> k,normalized (depth+1) v) fields)
  | `List values -> `List (List.map (normalized (depth+1)) values)
  | `Float x when not (Float.is_finite x) -> raise Malformed
  | value -> value

let json input =
  if not (String.is_valid_utf_8 input && shallow_source input) then raise Malformed;
  match Yojson.Basic.from_string input with
  | value -> normalized 0 value
  | exception Yojson.Json_error _ -> raise Malformed

let equal_json input expected =
  let actual = json input in
  actual = normalized 0 expected
