(* Offline only. Validate with the runtime catalog implementation before writing
   any source. Only checked identifiers and quoted strings enter generated code. *)
module T = Framework_core.Translation
module J = Framework_core.Structured_json
module Map = Map.Make (String)
let error fmt = Printf.ksprintf (fun s -> raise (Invalid_argument s)) fmt
let require what = function Some x -> x | None -> error "invalid %s" what
let quote = Printf.sprintf "%S"
let list f xs = "[" ^ String.concat "; " (List.map f xs) ^ "]"

let identifier name =
  let reserved = String.split_on_char ' '
    "and as asr assert begin class constraint do done downto else end exception external false for fun function functor if in include inherit initializer land lazy let lor lsl lsr lxor match method mod module mutable new nonrec object of open or private rec sig struct then to true try type val virtual when while with" in
  if name = "" || name.[0] < 'a' || name.[0] > 'z' ||
     not (String.for_all (function 'a'..'z' | '0'..'9' | '_' -> true | _ -> false) name)
     || List.mem name reserved then error "invalid OCaml identifier %S" name;
  name

type form = Plain | Plural of T.category * string

let split name =
  let category = function
    | "zero" -> T.Zero | "one" -> One | "two" -> Two
    | "few" -> Few | "many" -> Many | "other" -> Other
    | _ -> error "unknown plural category in %S" name
  in
  match String.split_on_char '#' name with
  | [key] -> key, Plain
  | [key; suffix] -> key, Plural (category suffix, String.capitalize_ascii suffix)
  | _ -> error "invalid key %S" name

let read path =
  let data = In_channel.with_open_bin path (fun input ->
    let bytes = Bytes.create 65537 in
    let rec loop pos =
      if pos = Bytes.length bytes then error "%S exceeds 64 KiB" path;
      let n = In_channel.input input bytes pos (Bytes.length bytes - pos) in
      if n = 0 then Bytes.sub_string bytes 0 pos else loop (pos+n)
    in loop 0) in
  let schema = J.dictionary ~min_items:1 ~max_items:256 (J.string ~max_bytes:512 ()) in
  match J.decode ~limits:(J.limits ~width:256 ()) schema data with
  | Error _ -> error "%S: expected a nonempty JSON object with unique string entries" path
  | Ok pairs ->
      List.fold_left (fun acc (name, value) ->
        let key, form = split name in
        Map.update key (fun old -> Some ((form,value) :: Option.value old ~default:[])) acc
      ) Map.empty pairs

(* Infer argument types from the fallback. Translation checks braces, names,
   required substitutions and permitted number formats in every language. *)
type kind = Text | Number
type packed = Pack : 'a T.parameters -> packed

let arguments key template =
  let rec scan acc i =
    match String.index_from_opt template i '{' with
    | None -> acc
    | Some j when j+1 < String.length template && template.[j+1] = '{' -> scan acc (j+2)
    | Some j ->
        let stop = require key (String.index_from_opt template (j+1) '}') in
        let token = String.sub template (j+1) (stop-j-1) in
        let name, kind = match String.split_on_char ',' token with
          | [name] -> identifier name, Text
          | [name; "number"] -> identifier name, Number
          | _ -> error "invalid placeholder in %S" key in
        if Map.exists (fun n k -> n = name && k <> kind) acc then
          error "inconsistent placeholder in %S" key;
        scan (Map.add name kind acc) (stop+1)
  in Map.bindings (scan Map.empty 0)

let rec parameters = function
  | [] -> Pack T.End, "T.End", "()"
  | (name,kind) :: rest ->
      let Pack tail, source, args = parameters rest in
      let value, ctor = match kind with
        | Text -> Pack (T.Text (name,tail)), "Text"
        | Number -> Pack (T.Integer (name,tail)), "Integer" in
      value, Printf.sprintf "T.%s (%S, %s)" ctor name source,
      Printf.sprintf "(_%s, %s)" name args

let compile (base, fallback, _) languages key forms =
  let name = identifier (String.map (function '.' -> '_' | c -> c) key) in
  let translations f = List.map (fun (tag,locale,table) ->
    let value, source = f (Map.find key table) in
    (locale,value), Printf.sprintf "(_locale %S, %s)" tag source) languages
    |> List.split in
  let declaration, entry, labels, render, values = match forms with
    | [Plain,template] ->
        let args = arguments key template in
        let Pack params, source, tuple = parameters args in
        let message = require key (T.message ~key params) in
        let rows, values = translations (function
          | [Plain,text] -> text, quote text
          | _ -> error "expected plain message %S" key) in
        Printf.sprintf "T.message ~key:%S (%s)" key source,
        T.entry message rows,
        String.concat " " (List.map (fun (n,_) -> "~" ^ n ^ ":_" ^ n) args),
        "T.render _catalog ~locale:_lang _msg " ^ tuple, ("entry",values)
    | _ ->
        let message = require key (T.cardinal ~key ~count:"count" T.End) in
        let rows, values = translations (fun fields ->
          let pairs, source = List.split (List.map (function
            | Plural (category,ctor),text ->
                (category,text), Printf.sprintf "(T.%s, %S)" ctor text
            | Plain,_ -> error "mixed plural and plain key %S" key) fields) in
          pairs, list Fun.id source) in
        Printf.sprintf "T.cardinal ~key:%S ~count:\"count\" T.End" key,
        T.cardinal_entry message rows, "~count:_count",
        "T.render_cardinal _catalog ~locale:_lang _msg ~count:_count ()",
        ("cardinal_entry",values)
  in
  ignore (require ("translations for " ^ key) (T.catalog ~fallback [entry]));
  let ctor, rows = values in
  let body = Printf.sprintf {|let %s =
  let module T = Framework_core.Translation in
  let _locale tag = Option.get (T.locale tag) in
  let _msg = Option.get (%s) in
  let _catalog = Option.get (T.catalog ~fallback:(_locale %S)
    [T.%s _msg %s]) in
  fun _lang %s ->
    match %s with
    | Some result -> T.text result
    | None -> Stdlib.invalid_arg %S
|} name declaration base ctor (list Fun.id rows) labels render
    ("invalid translation arguments for " ^ key) in
  name, body

let run args =
  let rec load seen = function
    | [] -> []
    | tag :: path :: rest when List.length seen < 8 ->
        let locale = require "language tag" (T.locale tag) in
        if List.mem locale seen then error "duplicate locale %S" tag;
        (tag,locale,read path) :: load (locale :: seen) rest
    | _ -> error "expected 1 to 8 LOCALE FILE pairs"
  in
  match load [] args with
  | [] -> error "usage: framework-lang-compile LOCALE FILE [LOCALE FILE ...]"
  | ((_,_,entries) as base) :: rest as languages ->
      if Map.cardinal entries > 64 then error "maximum 64 messages";
      List.iter (fun (tag,_,table) ->
        if not (Map.equal (fun _ _ -> true) entries table) then
          error "%S: keys differ from fallback" tag) rest;
      let functions = Map.fold (fun key forms acc ->
        let name, body = compile base languages key forms in
        if Map.mem name acc then error "generated name collision %S" name;
        Map.add name body acc) entries Map.empty in
      Map.iter (fun _ -> print_endline) functions

let () =
  try run (List.tl (Array.to_list Sys.argv)) with
  | Invalid_argument reason | Sys_error reason ->
      Printf.eprintf "framework-lang-compile: %s\n" reason;
      exit 1
