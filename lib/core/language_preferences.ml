let letter = function 'a'..'z' -> true | _ -> false
let digit = function '0'..'9' -> true | _ -> false

let locale value =
  if String.length value > 35 then None else
  let value = String.lowercase_ascii value in
  match String.split_on_char '-' value with
  | primary :: rest when String.length primary >= 2 && String.length primary <= 8 &&
      String.for_all letter primary &&
      List.for_all (fun part ->
        String.length part >= 1 && String.length part <= 8 &&
        String.for_all (fun c -> letter c || digit c) part) rest -> Some value
  | _ -> None

let ( let* ) = Option.bind

let quality value =
  match String.split_on_char '.' value with
  | ["1"] -> Some 1000 | ["0"] -> Some 0
  | [whole; fraction] when String.length fraction <= 3 && String.for_all digit fraction ->
      let digits = fraction ^ String.make (3 - String.length fraction) '0' in
      let fraction = int_of_string digits in
      (match whole with
       | "0" -> Some fraction
       | "1" when fraction = 0 -> Some 1000
       | _ -> None)
  | _ -> None

let preference entry =
  let rank parameter =
    let parameter = String.lowercase_ascii (String.trim parameter) in
    if String.starts_with ~prefix:"q=" parameter then
      quality (String.sub parameter 2 (String.length parameter - 2))
    else None in
  let parsed = match String.split_on_char ';' entry with
    | [tag] -> Some (String.trim tag, 1000)
    | [tag; parameter] -> Option.map (fun q -> String.trim tag,q) (rank parameter)
    | _ -> None in
  let* tag,quality = parsed in
  if tag = "*" then Some (tag,quality)
  else Option.map (fun locale -> locale,quality) (locale tag)

let rec lookup find tag =
  match find tag with
  | Some _ as selected -> selected
  | None -> Option.bind (String.rindex_opt tag '-') (fun stop -> lookup find (String.sub tag 0 stop))

let find_parent find tag = Option.bind (locale tag) (lookup find)

type t = (string * int) list

let max_bytes = 256
let max_ranges = 16

let parse = function
  | Some raw when String.length raw <= max_bytes ->
      let ranges = String.split_on_char ',' raw in
      if List.compare_length_with ranges max_ranges > 0 then [] else
      let ranked = List.filter_map preference ranges
        |> List.stable_sort (fun (_,left) (_,right) -> Int.compare right left) in
      let excluded = List.filter_map (function tag,0 -> Some tag | _ -> None) ranked in
      let rec unique seen = function
        | [] -> []
        | (tag,q) :: rest when List.mem tag seen || (q > 0 && List.mem tag excluded) ->
            unique seen rest
        | ((tag,_) as range) :: rest -> range :: unique (tag :: seen) rest in
      unique [] ranked
  | _ -> []

let of_fields fields =
  let rec fits remaining = function
    | [] -> true
    | field :: rest ->
        let length = String.length field in
        length <= remaining && fits (remaining - length - 1) rest in
  match fields with
  | [] -> []
  | [field] -> parse (Some field)
  | _ when List.compare_length_with fields max_ranges <= 0 && fits max_bytes fields ->
      parse (Some (String.concat "," fields))
  | _ -> []

let select ~fallback:(default_tag,default_value) ~find ~alternatives preferences =
  (* The most specific named range controls an authored tag. *)
  let quality_for tag =
    let matches range = range = tag ||
      (String.starts_with ~prefix:range tag && String.length tag > String.length range &&
       tag.[String.length range] = '-') in
    List.fold_left (fun best (range,q) ->
      if not (matches range) then best else
      let length = String.length range in
      match best with
      | None -> Some (length,q)
      | Some (old,_) when length > old -> Some (length,q)
      | _ -> best) None preferences in
  let allowed quality tag =
    match quality_for tag with
    | Some (_,weight) when weight < quality -> None
    | _ -> find tag in
  let wildcard () =
    if Option.is_none (quality_for default_tag) then Some default_value else
    List.find_map (fun tag -> if Option.is_none (quality_for tag) then find tag else None)
      (alternatives ()) in
  let candidate = function
    | _,0 -> None
    | "*",_ -> wildcard ()
    | tag,quality -> lookup (allowed quality) tag in
  Option.value ~default:default_value (List.find_map candidate preferences)
