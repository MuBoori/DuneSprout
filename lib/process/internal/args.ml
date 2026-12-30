type text_class = Word | Line | Unrestricted_line

type 'a value =
  | Int : { min : int; max : int } -> int value
  | Choice : ('a * string) list -> 'a value
  | Text : { text_class : text_class; max_bytes : int } -> string value

let int ~min ~max = Int { min; max }
let choice entries = Choice entries
let text text_class ~max_bytes = Text { text_class; max_bytes }

type (_, _) t =
  | Empty : ('r, 'r) t
  | Literal : string * ('f, 'r) t -> ('f, 'r) t
  | Flag : string * ('f, 'r) t -> (bool -> 'f, 'r) t
  | Option : string * 'a value * ('f, 'r) t -> ('a -> 'f, 'r) t
  | Option_pair : string * 'a value * ('f, 'r) t -> ('a -> 'f, 'r) t
  | Positional : 'a value * ('f, 'r) t -> ('a -> 'f, 'r) t
  | Terminator : ('f, 'r) t -> ('f, 'r) t

let empty = Empty
let literal text rest = Literal (text, rest)
let flag name rest = Flag (name, rest)
let option name value rest = Option (name, value, rest)
let option_pair name value rest = Option_pair (name, value, rest)
let positional value rest = Positional (value, rest)
let terminator rest = Terminator rest

let argv_elements = 64
let argv_bytes = 65_536

let for_all_characters accepted text =
  let rec from i =
    i >= String.length text ||
    let decoded = String.get_utf_8_uchar text i in
    Uchar.utf_decode_is_valid decoded && accepted (Uchar.to_int (Uchar.utf_decode_uchar decoded))
    && from (i + Uchar.utf_decode_length decoded) in
  from 0

let hidden c =
  c < 0x20 || (c >= 0x7F && c <= 0x9F) || c = 0x2028 || c = 0x2029
  (* Unicode Bidi_Control *)
  || c = 0x061C || c = 0x200E || c = 0x200F || (c >= 0x202A && c <= 0x202E) || (c >= 0x2066 && c <= 0x2069)
  (* zero-width space, word joiner and invisible operators, byte order mark, tags *)
  || c = 0x200B || (c >= 0x2060 && c <= 0x2064) || c = 0xFEFF || (c >= 0xE0000 && c <= 0xE007F)
  (* noncharacters *)
  || (c >= 0xFDD0 && c <= 0xFDEF) || c land 0xFFFE = 0xFFFE

let plain = for_all_characters (fun c -> not (hidden c))
let constant text = text <> "" && plain text

let word_character c = c < 0x80 && match Char.chr c with
  | 'A' .. 'Z' | 'a' .. 'z' | '0' .. '9' | '_' | '-' | '.' -> true
  | _ -> false
let line_character c =
  not (hidden c) && if c < 0x80 then not (String.contains "/\\@=:~|" (Char.chr c))
                    else not (List.mem c Framework_lookalikes.code_points)

let in_class text_class text =
  text <> "" && match text_class with
  | Word -> text.[0] <> '.' && for_all_characters word_character text
  | Line -> text.[0] <> '.' && text.[0] <> '+' && for_all_characters line_character text
  | Unrestricted_line -> plain text

(* [dash]: the program cannot read this position as an option, because the
   value follows [=] or the terminator. A lone [-] often means standard input
   and is refused in every position. *)
let placed ~dash text = text <> "-" && (dash || not (String.starts_with ~prefix:"-" text))

let render : type a. dash:bool -> a value -> a -> string option = fun ~dash value given ->
  let rendered = match value with
    | Int { min; max } -> if given >= min && given <= max then Some (string_of_int given) else None
    | Choice entries ->
        (* Comparing functional or abstract values raises. *)
        (match List.find_opt (fun (key, _) -> key = given) entries with
         | found -> Option.map snd found
         | exception Invalid_argument _ -> None)
    | Text { text_class; max_bytes } ->
        if String.length given <= max_bytes && in_class text_class given then Some given else None in
  Option.bind rendered (fun text -> if placed ~dash text then Some text else None)

(* Every key equals itself and no other. *)
let rec distinct = function
  | [] -> true
  | key :: rest -> key = key && not (List.mem key rest) && distinct rest

let valid_value : type a. dash:bool -> a value -> bool = fun ~dash -> function
  | Int { min; max } -> min <= max && (dash || min >= 0)
  | Choice entries ->
      entries <> [] && List.for_all (fun (_, text) -> constant text && placed ~dash text) entries
      && (try distinct (List.map fst entries) with Invalid_argument _ -> false)
  | Text { max_bytes; text_class = _ } -> max_bytes >= 1 && max_bytes <= argv_bytes

let long_name name =
  let n = String.length name in
  n >= 3 && String.starts_with ~prefix:"--" name && name.[2] <> '-'
  && String.for_all (function 'a' .. 'z' | '0' .. '9' | '-' -> true | _ -> false) name

let short_name name =
  String.length name = 2 && name.[0] = '-'
  && match name.[1] with 'A' .. 'Z' | 'a' .. 'z' | '0' .. '9' -> true | _ -> false

let option_name name = short_name name || long_name name

(* [bytes] counts the constants that every call writes, so not the flags. *)
let valid ~argv0 template =
  let rec from : type f r. ended:bool -> int -> int -> (f, r) t -> bool = fun ~ended elements bytes -> function
    | Empty -> elements <= argv_elements && bytes <= argv_bytes
    (* [--] is written only by [terminator], which the rules below depend on. *)
    | Literal (text, rest) ->
        constant text && text <> "--" && from ~ended (elements + 1) (bytes + String.length text) rest
    | Flag (name, rest) -> not ended && option_name name && from ~ended (elements + 1) bytes rest
    | Option (name, value, rest) ->
        not ended && long_name name && valid_value ~dash:true value
        && from ~ended (elements + 1) (bytes + String.length name + 1) rest
    | Option_pair (name, value, rest) ->
        not ended && option_name name && valid_value ~dash:false value
        && from ~ended (elements + 2) (bytes + String.length name) rest
    | Positional (value, rest) -> valid_value ~dash:ended value && from ~ended (elements + 1) bytes rest
    | Terminator rest -> not ended && from ~ended:true (elements + 1) (bytes + 2) rest in
  from ~ended:false 1 (Option.fold ~none:0 ~some:String.length argv0) template

type value_shape =
  | Integer of { min : int; max : int }
  | One_of of int
  | Text_of of { text_class : text_class; max_bytes : int }
type element = Constant | Switch of string | Assigned of string * value_shape | Pair of string * value_shape
  | Operand of value_shape | End_of_options

let value_shape : type a. a value -> value_shape = function
  | Int { min; max } -> Integer { min; max }
  | Choice entries -> One_of (List.length entries)
  | Text { text_class; max_bytes } -> Text_of { text_class; max_bytes }

let rec shape : type f r. (f, r) t -> element list = function
  | Empty -> []
  | Literal (_, rest) -> Constant :: shape rest
  | Flag (name, rest) -> Switch name :: shape rest
  | Option (name, value, rest) -> Assigned (name, value_shape value) :: shape rest
  | Option_pair (name, value, rest) -> Pair (name, value_shape value) :: shape rest
  | Positional (value, rest) -> Operand (value_shape value) :: shape rest
  | Terminator rest -> End_of_options :: shape rest

type 'a hidden = < value : 'a >
let hide value = object method value = value end

(* An unfinished call is a closure, and hashing one follows what it holds. What
   the caller gave is therefore only ever in a hidden value, a new one at each
   step, so that equal steps cannot be recognised either. *)
let apply template finish =
  let rec from : type f r. ended:bool -> (string list option -> r) -> string list option hidden -> (f, r) t -> f =
    fun ~ended finish reversed ->
      let add text = Option.map (List.cons text) reversed#value in
      let add_value prefix rendered = Option.bind rendered (fun text -> add (prefix ^ text)) in
      function
      | Empty -> finish (Option.map List.rev reversed#value)
      | Literal (text, rest) -> from ~ended finish (hide (add text)) rest
      | Flag (name, rest) -> fun present ->
          from ~ended finish (hide (if present then add name else reversed#value)) rest
      | Option (name, value, rest) -> fun given ->
          from ~ended finish (hide (add_value (name ^ "=") (render ~dash:true value given))) rest
      | Option_pair (name, value, rest) -> fun given ->
          let pair text = Option.map (List.cons text) (add name) in
          from ~ended finish (hide (Option.bind (render ~dash:false value given) pair)) rest
      | Positional (value, rest) -> fun given ->
          from ~ended finish (hide (add_value "" (render ~dash:ended value given))) rest
      | Terminator rest -> from ~ended:true finish (hide (add "--")) rest in
  from ~ended:false finish (hide (Some [])) template
