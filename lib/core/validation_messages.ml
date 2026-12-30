type code = Invalid_choice | Domain of Domain_validation.code
type key = { path : Structured_json.segment list; code : code }
type locale = string
module Keys = Map.Make (struct type t = key let compare = Stdlib.compare end)
module Locales = Map.Make (String)
type selection = { locale : locale; messages : string Keys.t }
type catalog = { fallback : selection; locales : selection Locales.t }
type document = { language : string; body : string }

let letter = function 'a'..'z' -> true | _ -> false
let digit = function '0'..'9' -> true | _ -> false
let field name =
  let length = String.length name in
  length >= 1 && length <= 64 && letter name.[0] &&
  String.for_all (fun c -> letter c || digit c || c = '_') name

let key ~path ~code =
  if path = [] || List.compare_length_with path 16 > 0 || not (List.for_all field path) then None
  else Some {path = List.map (fun name -> Structured_json.Field name) path; code}

let of_domain (issue : Domain_validation.issue) =
  {path = issue.path; code = Domain issue.code}

let locale = Language_preferences.locale
let locale_name locale = locale

let ( let* ) = Option.bind

let authored value =
  value <> "" && String.length value <= 160 && String.is_valid_utf_8 value &&
  String.for_all (fun c -> c >= ' ' && c <> '\127') value

let message_key key = match key.path with
  | Structured_json.Index _ :: path -> {key with path}
  | _ -> key

let selection (locale,messages) =
  if messages = [] || List.compare_length_with messages 64 > 0 then None else
  let add messages (key,value) =
    let* messages = messages in
    let key = message_key key in
    if Keys.mem key messages || not (authored value) then None
    else Some (Keys.add key value messages) in
  let* messages = List.fold_left add (Some Keys.empty) messages in
  Some {locale; messages}

let catalog ~fallback locales =
  if List.compare_length_with locales 8 > 0 then None else
  let add locales definition =
    let* locales = locales in
    let* selected = selection definition in
    if Locales.mem selected.locale locales then None else
    Some (Locales.add selected.locale selected locales) in
  let* locales = List.fold_left add (Some Locales.empty) locales in
  let* fallback = Locales.find_opt fallback locales in
  let complete _ selection =
    Keys.cardinal selection.messages = Keys.cardinal fallback.messages &&
    Keys.for_all (fun key _ -> Keys.mem key selection.messages) fallback.messages in
  if Locales.for_all complete locales then Some {fallback; locales} else None

let select catalog ~accept_language =
  Language_preferences.select ~fallback:(catalog.fallback.locale,catalog.fallback)
    ~alternatives:(fun () -> List.of_seq (Locales.to_seq catalog.locales |> Seq.map fst))
    ~find:(fun tag -> Locales.find_opt tag catalog.locales) (Language_preferences.parse accept_language)

let selected_language selection = selection.locale
let message selection key = Keys.find_opt (message_key key) selection.messages

let code_name = function
  | Invalid_choice -> "invalid_choice"
  | Domain code -> Domain_validation.code_name code

let pointer path =
  let segment = function
    | Structured_json.Field name -> name
    | Structured_json.Index index -> string_of_int index in
  "/" ^ String.concat "/" (List.map segment path)

let json selection keys =
  if keys = [] || List.compare_length_with keys 16 > 0 then None else
  let rec resolve = function
    | [] -> Some []
    | key :: remaining ->
        let* detail = message selection key in
        let* rest = resolve remaining in
        Some ((key,detail)::rest) in
  let* issues = resolve keys in
  let output = Buffer.create 256 in
  let encoder = Jsonm.encoder (`Buffer output) in
  let lexeme l = ignore (Jsonm.encode encoder (`Lexeme l)) in
  let field name value = lexeme (`Name name); lexeme (`String value) in
  lexeme `Os; lexeme (`Name "errors"); lexeme `As;
  List.iter (fun (key,detail) ->
    lexeme `Os;
    field "status" "422";
    field "code" (code_name key.code);
    field "detail" detail;
    lexeme (`Name "source"); lexeme `Os;
    field "pointer" (pointer key.path);
    lexeme `Oe; lexeme `Oe) issues;
  lexeme `Ae; lexeme `Oe;
  ignore (Jsonm.encode encoder `End);
  Some {language = selection.locale; body = Buffer.contents output}

let body document = document.body
let language document = document.language
