type locale = Validation_messages.locale
let locale = Validation_messages.locale

type date = {year : int; month : int; day : int}

let date ~year ~month ~day =
  let last_day = match month with
    | 1 | 3 | 5 | 7 | 8 | 10 | 12 -> 31
    | 4 | 6 | 9 | 11 -> 30
    | 2 -> if year mod 4 = 0 && (year mod 100 <> 0 || year mod 400 = 0) then 29 else 28
    | _ -> 0 in
  if year >= 1 && year <= 9999 && day >= 1 && day <= last_day then Some {year;month;day} else None

type _ parameters =
  | End : unit parameters
  | Text : string * 'rest parameters -> (string * 'rest) parameters
  | Integer : string * 'rest parameters -> (int * 'rest) parameters
  | Date : string * 'rest parameters -> (date * 'rest) parameters

module Names = Set.Make (String)
module Strings = Map.Make (String)

type 'a message = { key : string; parameters : 'a parameters; names : Names.t; identity : unit ref }
type category = Zero | One | Two | Few | Many | Other
type 'a cardinal = { count_name : string; declaration : (int * 'a) message }
type entry =
  | Entry : 'a message * (locale * string) list -> entry
  | Cardinal_entry : 'a cardinal * (locale * (category * string) list) list -> entry
type integer_format = {group : string; minus : string; arabic_digits : bool}
type piece = Literal of string | Argument of string | Grouped_integer of string * integer_format
type rules = English | Arabic
type template = Plain of piece list | Cardinal_forms of rules * (category * piece list) list
type translations = { identity : unit ref; templates : template Strings.t }
type catalog = { fallback : string; messages : translations Strings.t }
type rendered = { language : string; text : string }

let ( let* ) = Option.bind

let identifier value =
  let letter = function 'a'..'z' -> true | _ -> false in
  let length = String.length value in
  length >= 1 && length <= 64 && letter value.[0] &&
  String.for_all (function '0'..'9' | '_' -> true | c -> letter c) value

let message ~key parameters =
  let add name names =
    if Names.cardinal names = 16 || not (identifier name) || Names.mem name names
    then None else Some (Names.add name names) in
  let rec collect : type a. Names.t -> a parameters -> Names.t option = fun names -> function
    | End -> Some names
    | Text (name,rest) ->
        let* names = add name names in collect names rest
    | Date (name,rest) ->
        let* names = add name names in collect names rest
    | Integer (name,rest) ->
        let* names = add name names in collect names rest in
  if String.length key > 64 || not (List.for_all identifier (String.split_on_char '.' key)) then None
  else
    let* names = collect Names.empty parameters in
    Some {key;parameters;names;identity=ref ()}

let entry message translations = Entry (message, translations)

let cardinal ~key ~count parameters =
  let* declaration = message ~key (Integer (count,parameters)) in
  Some {count_name=count;declaration}

let cardinal_entry declaration translations = Cardinal_entry (declaration,translations)

let line ~limit value =
  String.length value <= limit && String.is_valid_utf_8 value &&
  String.for_all (fun c -> c >= ' ' && c <> '\127') value

type locale_profile = English_us | German | Arabic_default | Egyptian

let locale_profile = function
  | "en" | "en-us" -> Some English_us
  | "de" | "de-de" -> Some German
  | "ar" -> Some Arabic_default
  | "ar-eg" -> Some Egyptian
  | _ -> None

let integer_format = function
  | English_us -> {group=","; minus="-"; arabic_digits=false}
  | German -> {group="."; minus="-"; arabic_digits=false}
  | Arabic_default -> {group=","; minus="\u{200E}-"; arabic_digits=false}
  | Egyptian -> {group="٬"; minus="\u{061C}-"; arabic_digits=true}

let rec field_kind : type a. string -> a parameters -> [ `Text | `Integer | `Date ] option =
  fun field -> function
  | End -> None
  | Text (name,rest) -> if field = name then Some `Text else field_kind field rest
  | Integer (name,rest) -> if field = name then Some `Integer else field_kind field rest
  | Date (name,rest) -> if field = name then Some `Date else field_kind field rest

let placeholder declaration language token =
  match String.split_on_char ',' token with
  | [name] ->
      let* kind = field_kind name declaration.parameters in
      if kind = `Date && Option.is_none (locale_profile language) then None
      else Some (name, Argument name)
  | [name;"number"] when field_kind name declaration.parameters = Some `Integer ->
      let* style = locale_profile language in
      Some (name, Grouped_integer (name,integer_format style))
  | _ -> None

let template ?optional declaration language source =
  let names = declaration.names in
  let required = match optional with None -> names | Some name -> Names.remove name names in
  let length = String.length source in
  if length = 0 || not (line ~limit:512 source) then None else
  let literal = Buffer.create length in
  let flush pieces =
    if Buffer.length literal = 0 then pieces else
    let piece = Literal (Buffer.contents literal) in
    Buffer.clear literal;
    piece :: pieces in
  let rec parse index seen count pieces =
    if index = length then
      if Names.subset required seen then Some (List.rev (flush pieces)) else None
    else match source.[index] with
    | ('{' | '}') as brace when index + 1 < length && source.[index+1] = brace ->
        Buffer.add_char literal brace; parse (index+2) seen count pieces
    | '{' when count < 32 ->
        let* stop = String.index_from_opt source (index+1) '}' in
        let token = String.sub source (index+1) (stop-index-1) in
        let* name,piece = placeholder declaration language token in
        parse (stop+1) (Names.add name seen) (count+1) (piece :: flush pieces)
    | '{' | '}' -> None
    | char -> Buffer.add_char literal char; parse (index+1) seen count pieces in
  parse 0 Names.empty 0 []

(* Integer subset of Unicode CLDR 49. Take the absolute value only after
   reducing the signed remainder, since the magnitude of min_int is not an int. *)
let cardinal_category rules count =
  match rules with
  | English -> if count = 1 || count = -1 then One else Other
  | Arabic ->
      match count with
      | 0 -> Zero
      | 1 | -1 -> One
      | 2 | -2 -> Two
      | _ ->
          let last_two = abs (count mod 100) in
          if last_two >= 3 && last_two <= 10 then Few
          else if last_two >= 11 then Many
          else Other

let compile_cardinal declaration optional language forms =
  let primary = match String.index_opt language '-' with
    | None -> language
    | Some stop -> String.sub language 0 stop in
  let* rules,required = match primary with
    | "en" -> Some (English,[One; Other])
    | "ar" -> Some (Arabic,[Zero; One; Two; Few; Many; Other])
    | _ -> None in
  if List.compare_length_with forms (List.length required) <> 0 ||
     not (List.for_all (fun category -> List.mem_assoc category forms) required) then None else
  let rec compile result = function
    | [] -> Some (Cardinal_forms (rules,result))
    | (category,source) :: rest ->
        let* pieces = template ~optional declaration language source in
        compile ((category,pieces) :: result) rest in
  compile [] forms

let catalog ~fallback entries =
  let fallback = Validation_messages.locale_name fallback in
  let add_message messages declaration translations decode =
    let add_template templates (language,source) =
      let* templates = templates in
      let language = Validation_messages.locale_name language in
      if Strings.mem language templates then None else
      let* compiled = decode language source in
      Some (Strings.add language compiled templates) in
    if Strings.mem declaration.key messages || List.compare_length_with translations 8 > 0 then None else
    let* templates = List.fold_left add_template (Some Strings.empty) translations in
    if not (Strings.mem fallback templates) then None else
    Some (Strings.add declaration.key {identity=declaration.identity;templates} messages) in
  let add_entry messages entry =
    let* messages = messages in
    match entry with
    | Entry (declaration,translations) ->
        add_message messages declaration translations (fun language source ->
          Option.map (fun pieces -> Plain pieces) (template declaration language source))
    | Cardinal_entry ({count_name;declaration},translations) ->
        add_message messages declaration translations (compile_cardinal declaration count_name) in
  if entries = [] || List.compare_length_with entries 64 > 0 then None else
  let* messages = List.fold_left add_entry (Some Strings.empty) entries in
  Some {fallback;messages}

let add_digit ~arabic_digits buffer digit =
  if arabic_digits then
    Buffer.add_utf_8_uchar buffer (Uchar.of_int (0x0660 + Char.code digit - Char.code '0'))
  else Buffer.add_char buffer digit

let format_date style date =
  let first,second,separator = match style with
    | English_us -> date.month,date.day,"/"
    | German -> date.day,date.month,"."
    | Arabic_default | Egyptian -> date.day,date.month,"\u{200F}/" in
  let output = Buffer.create 24 in
  let part n = String.iter (add_digit ~arabic_digits:(style = Egyptian) output) (string_of_int n) in
  part first; Buffer.add_string output separator;
  part second; Buffer.add_string output separator;
  part date.year;
  Buffer.contents output

let arguments language parameters values =
  let rec collect : type a. string Strings.t -> a parameters -> a -> string Strings.t option =
    fun arguments parameters values -> match parameters,values with
    | End, () -> Some arguments
    | Text (name,rest), (value, tail) ->
        if line ~limit:256 value then collect (Strings.add name value arguments) rest tail else None
    | Date (name,rest), (value, tail) ->
        let* style = locale_profile language in
        collect (Strings.add name (format_date style value) arguments) rest tail
    | Integer (name,rest), (value, tail) ->
        collect (Strings.add name (string_of_int value) arguments) rest tail in
  collect Strings.empty parameters values

type preferences = Language_preferences.t
let preferences = Language_preferences.parse

type preference = Explicit of locale | Header of preferences

let registered catalog message =
  let* translations = Strings.find_opt message.key catalog.messages in
  if translations.identity == message.identity then Some translations else None

let lookup catalog preference message =
  let* translations = registered catalog message in
  let find tag = Option.map (fun template -> tag,template) (Strings.find_opt tag translations.templates) in
  match preference with
  | Explicit locale ->
      (match Language_preferences.find_parent find (Validation_messages.locale_name locale) with
       | Some _ as selected -> selected
       | None -> find catalog.fallback)
  | Header preferences ->
      let* fallback = find catalog.fallback in
      Some (Language_preferences.select ~fallback:(catalog.fallback,fallback) ~find
        ~alternatives:(fun () -> List.of_seq (Strings.to_seq translations.templates |> Seq.map fst)) preferences)

let grouped_integer format decimal =
  let length = String.length decimal in
  let first_digit = if decimal.[0] = '-' then 1 else 0 in
  if length - first_digit <= 3 && not format.arabic_digits &&
     (first_digit = 0 || format.minus = "-") then decimal else
  let output = Buffer.create (length * 3) in
  if first_digit = 1 then Buffer.add_string output format.minus;
  for index = first_digit to length - 1 do
    if index > first_digit && (length - index) mod 3 = 0 then Buffer.add_string output format.group;
    add_digit ~arabic_digits:format.arabic_digits output decimal.[index]
  done;
  Buffer.contents output

let interpolate language pieces parameters values =
  let* values = arguments language parameters values in
  let output = Buffer.create 128 in
  let rec emit = function
    | [] -> Some {language;text=Buffer.contents output}
    | piece :: rest ->
        let* value = match piece with
          | Literal value -> Some value
          | Argument name -> Strings.find_opt name values
          | Grouped_integer (name,format) ->
              Option.map (grouped_integer format) (Strings.find_opt name values) in
        if String.length value > 4096 - Buffer.length output then None else
        (Buffer.add_string output value; emit rest) in
  emit pieces

let render_message catalog preference message values =
  let* language,selected = lookup catalog preference message in
  match selected with
  | Plain pieces -> interpolate language pieces message.parameters values
  | Cardinal_forms _ -> None

let render_count catalog preference {declaration;_} ~count values =
  let* language,selected = lookup catalog preference declaration in
  match selected with
  | Plain _ -> None
  | Cardinal_forms (rules,forms) ->
      let* pieces = List.assoc_opt (cardinal_category rules count) forms in
      interpolate language pieces declaration.parameters (count,values)

let render catalog ~locale = render_message catalog (Explicit locale)
let render_cardinal catalog ~locale = render_count catalog (Explicit locale)
let render_preferred catalog ~preferences = render_message catalog (Header preferences)
let render_cardinal_preferred catalog ~preferences = render_count catalog (Header preferences)

let render_pair catalog ~locale (first, first_values) (second, second_values) =
  let* left = registered catalog first in
  let* right = registered catalog second in
  let common language =
    match Strings.find_opt language left.templates, Strings.find_opt language right.templates with
    | Some (Plain left), Some (Plain right) -> Some (language, left, right)
    | _ -> None in
  let* language,left,right =
    match Language_preferences.find_parent common (Validation_messages.locale_name locale) with
    | Some _ as result -> result
    | None -> common catalog.fallback in
  let* first = interpolate language left first.parameters first_values in
  let* second = interpolate language right second.parameters second_values in
  Some (first, second)

let language rendered = rendered.language
let text rendered = rendered.text
