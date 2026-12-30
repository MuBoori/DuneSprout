let max_bytes = 32_768
let max_nodes = 1_024
let max_depth = 24

type source = { text : string; mutable pos : int; mutable nodes : int }
exception Invalid of int * string

let fail_at pos message = raise (Invalid (pos, message))
let fail src message = fail_at src.pos message
let end_of_source src = src.pos = String.length src.text

let at src token =
  let length = String.length token in
  length <= String.length src.text - src.pos
  && String.starts_with ~prefix:token (String.sub src.text src.pos length)

let take src token =
  if not (at src token) then fail src ("expected " ^ token);
  src.pos <- src.pos + String.length token

let is_space = function ' ' | '\t' | '\r' | '\n' -> true | _ -> false
let is_horizontal_space = function ' ' | '\t' -> true | _ -> false
let skip src predicate =
  while not (end_of_source src) && predicate src.text.[src.pos] do
    src.pos <- src.pos + 1
  done

let lower = function 'a' .. 'z' -> true | _ -> false
let upper = function 'A' .. 'Z' -> true | _ -> false
let ident_char = function 'a' .. 'z' | 'A' .. 'Z' | '0' .. '9' | '_' -> true | _ -> false

let reserved = ["and"; "as"; "asr"; "assert"; "begin"; "class"; "constraint"; "do"; "done";
  "downto"; "effect"; "else"; "end"; "exception"; "external"; "false"; "for"; "fun";
  "function"; "functor"; "if"; "in"; "include"; "inherit"; "initializer"; "land"; "lazy";
  "let"; "lor"; "lsl"; "lsr"; "lxor"; "match"; "method"; "mod"; "module"; "mutable";
  "new"; "nonrec"; "object"; "of"; "open"; "or"; "private"; "rec"; "sig";
  "struct"; "then"; "to"; "true"; "try"; "type"; "val"; "virtual"; "when"; "while"; "with"]

let identifier initial name =
  String.length name > 0 && String.length name <= 64 &&
  initial name.[0] && String.for_all ident_char name && not (List.mem name reserved)

let qualified_type pos name =
  match List.rev (String.split_on_char '.' name) with
  | label :: (_ :: _ as modules)
    when identifier lower label && List.for_all (identifier upper) modules -> name
  | _ -> fail_at pos "expected a module-qualified model type"

type path = { pos : int; name : string }

let path bindings pos name =
  match String.split_on_char '.' name with
  | binding :: (_ :: _ as fields)
    when List.mem binding bindings && List.for_all (identifier lower) fields -> { pos; name }
  | _ -> fail_at pos "expected a field path from a bound model or item"

(* Token offsets are retained for compile-time type diagnostics. *)
let fields src closing =
  let rec loop acc =
    skip src is_horizontal_space;
    if at src closing then (take src closing; List.rev acc)
    else if end_of_source src || src.text.[src.pos] = '\n' then fail src "unterminated directive"
    else
      let start = src.pos in
      while not (end_of_source src || at src closing || is_space src.text.[src.pos]) do
        src.pos <- src.pos + 1
      done;
      if src.pos = start then fail src "invalid directive";
      loop ((start, String.sub src.text start (src.pos - start)) :: acc)
  in
  loop []

let interpolation src bindings =
  take src "{{";
  match fields src "}}" with
  | [pos, name] -> path bindings pos name
  | (pos, _) :: _ -> fail_at pos "expected one field path"
  | [] -> fail src "expected a field path"

type text_part = Literal of string | Interpolate of path
type node =
  | Text of text_part
  | Paragraph of node list
  | Heading of node list
  | Division of node list
  | Link of path * text_part list
  | If of path * node list * node list
  | For of path * path * node list

type context = Block | Inline | Label

let add_node src =
  src.nodes <- src.nodes + 1;
  if src.nodes > max_nodes then fail src "node limit exceeded"

let literal (src : source) =
  let start = src.pos in
  while not (end_of_source src || at src "<" || at src "{{" || at src "{%") do
    src.pos <- src.pos + 1
  done;
  Literal (String.sub src.text start (src.pos - start))

let rec sequence src bindings context depth stops =
  if depth > max_depth then fail src "nesting limit exceeded";
  let rec loop nodes =
    if end_of_source src then
      if stops = [] then List.rev nodes, "" else fail src "missing closing tag or directive"
    else if at src "{%" then (
      let start = src.pos in
      take src "{%";
      match fields src "%}" with
      | [_, word] when not (String.starts_with ~prefix:"<" word) && List.mem word stops -> List.rev nodes, word
      | [_, "if"; pos, condition] when context <> Label ->
          add_node src;
          let condition = path bindings pos condition in
          let yes, stop = sequence src bindings context (depth + 1) ["else"; "endif"] in
          let no = if stop = "else" then fst (sequence src bindings context (depth + 1) ["endif"]) else [] in
          loop (If (condition, yes, no) :: nodes)
      | [_, "for"; var_pos, variable; _, "in"; pos, values] when context = Block ->
          add_node src;
          if not (identifier lower variable) || List.mem variable bindings then
            fail_at var_pos "invalid or shadowed item binding";
          let values = path bindings pos values in
          let children, _ = sequence src (variable :: bindings) Block (depth + 1) ["endfor"] in
          loop (For ({pos = var_pos; name = variable}, values, children) :: nodes)
      | _ -> fail_at start "unsupported or misplaced directive")
    else if at src "<" then
      match List.find_opt (at src) (List.filter (String.starts_with ~prefix:"<") stops) with
      | Some closing -> take src closing; List.rev nodes, closing
      | None ->
          add_node src;
          let element opening closing context constructor =
            take src opening;
            let children, _ = sequence src bindings context (depth + 1) [closing] in
            constructor children
          in
          let node = match context with
          | Block when at src "<p>" -> element "<p>" "</p>" Inline (fun children -> Paragraph children)
          | Block when at src "<h1>" -> element "<h1>" "</h1>" Inline (fun children -> Heading children)
          | Block when at src "<div>" -> element "<div>" "</div>" Block (fun children -> Division children)
          | Inline when at src "<a href=\"" ->
              take src "<a href=\"";
              let destination = interpolation src bindings in
              take src "\">";
              let label, _ = sequence src bindings Label (depth + 1) ["</a>"] in
              let label = List.map (function Text part -> part | _ -> assert false) label in
              Link (destination, label)
          | _ -> fail src "unsupported or misplaced markup"
          in
          loop (node :: nodes)
    else if context = Block then (
      let before = src.pos in
      skip src is_space;
      if src.pos = before then fail src "expected block markup";
      loop nodes)
    else (
      add_node src;
      let part = if at src "{{" then Interpolate (interpolation src bindings) else literal src in
      loop (Text part :: nodes))
  in
  loop []

let validate src =
  let rec loop line_start pos =
    if pos < String.length src.text then (
      let byte = Char.code src.text.[pos] in
      if (byte < 32 && not (is_space src.text.[pos])) || byte = 127 then
        fail_at pos "unsupported control byte";
      let decoded = String.get_utf_8_uchar src.text pos in
      if not (Uchar.utf_decode_is_valid decoded) then fail_at pos "invalid UTF-8";
      let next = pos + Uchar.utf_decode_length decoded in
      let crlf = byte = 13 && next < String.length src.text && src.text.[next] = '\n' in
      if next - line_start > 1024 && byte <> 10 && not crlf then
        fail_at pos "line byte limit exceeded";
      loop (if byte = 10 then next else line_start) next)
  in
  loop 0 0

let parse src =
  validate src;
  skip src is_space;
  take src "{%";
  let model_type = match fields src "%}" with
    | [_, "model"; pos, name] -> { pos; name = qualified_type pos name }
    | _ -> fail src "expected a model declaration"
  in
  model_type, fst (sequence src ["model"] Block 0 [])

let location (src : source) pos =
  let line = ref 1 and line_start = ref 0 in
  for index = 0 to pos - 1 do
    if src.text.[index] = '\n' then (incr line; line_start := index + 1)
  done;
  !line, pos - !line_start + 1

let emit input_name src model_type nodes =
  let output = Buffer.create 4096 in
  let out = Buffer.add_string output in
  let format args = Printf.bprintf output args in
  let field (path : path) =
    let line, column = location src path.pos in
    format "\n# %d %S\n%s%s\n" line input_name (String.make (column - 1) ' ') path.name
  in
  let part = function Literal value -> format "%S" value | Interpolate path -> field path in
  let rec segments fixed acc = function
    | [] -> List.rev (flush fixed acc)
    | If (condition, yes, no) :: rest ->
        segments [] (`Branch (condition, yes, no) :: flush fixed acc) rest
    | node :: rest -> segments (node :: fixed) acc rest
  and flush fixed acc =
    if fixed = [] then acc else `Fixed (List.rev fixed) :: acc
  in
  let rec list nodes =
    match segments [] [] nodes with
    | [] -> out "[]"
    | [segment] -> emit_segment segment
    | grouped ->
        out "(Stdlib.List.concat [";
        List.iter (fun segment -> emit_segment segment; out ";\n") grouped;
        out "])"
  and emit_segment = function
    | `Fixed nodes ->
        out "[";
        List.iter (fun node -> emit_node node; out ";\n") nodes;
        out "]"
    | `Branch (condition, yes, no) ->
        out "(if "; field condition; out " then "; list yes; out " else "; list no; out ")"
  and emit_node = function
    | Text text -> out "V.text "; part text
    | Paragraph children -> out "V.p "; list children
    | Heading children -> out "V.h1 "; list children
    | Division children -> out "V.div "; list children
    | Link (destination, label) ->
        out "V.a "; field destination; out " ~label:(";
        (match label with
         | [] -> out "\"\""
         | [text] -> part text
         | values ->
             out "Stdlib.String.concat \"\" [";
             List.iter (fun value -> part value; out ";") values;
             out "]");
        out ")"
    | If _ -> assert false
    | For (binding, values, children) ->
        (* Specialize the list renderer first so OCaml knows the item record
           type when it resolves fields in the callback. *)
        out "(let _view_list = V.unordered_list "; field values;
        format " in _view_list ~item:(fun %s -> Stdlib.ignore %s; " binding.name binding.name;
        list children;
        out "))"
  in
  out "let render ~(model : "; field model_type; out ") : Framework_view.View.block list =\n";
  out "  let module V = Framework_view.View in\n  Stdlib.ignore model;\n  ";
  list nodes;
  out "\n";
  Buffer.contents output

let read filename =
  In_channel.with_open_bin filename (fun channel ->
    let buffer = Bytes.create (max_bytes + 1) in
    let rec fill offset =
      if offset > max_bytes then fail_at 0 "byte limit exceeded";
      let count = In_channel.input channel buffer offset (Bytes.length buffer - offset) in
      if count = 0 then Bytes.sub_string buffer 0 offset else fill (offset + count)
    in
    fill 0)

let json_location (line, column) = ["line", `Int line; "column", `Int column]

let inspect src model nodes =
  let located (p : path) = json_location (location src p.pos) in
  let use bindings context (p : path) extra =
    let root = String.sub p.name 0 (String.index p.name '.') in
    `Assoc (["context", `String context; "path", `String p.name;
             "binding_id", `Int (List.assoc root bindings)] @ located p @ extra)
  in
  let text bindings = function
    | Literal _ -> []
    | Interpolate p -> [use bindings "text" p []]
  in
  let rec walk bindings nodes = List.concat_map (node bindings) nodes
  and node bindings = function
    | Text part -> text bindings part
    | Paragraph children | Heading children | Division children -> walk bindings children
    | Link (destination, label) ->
        use bindings "safe_url" destination [] :: List.concat_map (text bindings) label
    | If (condition, yes, no) ->
        use bindings "condition" condition [] :: (walk bindings yes @ walk bindings no)
    | For (binding, values, children) ->
        let id = binding.pos + 1 in
        let item = `Assoc (["id", `Int id; "name", `String binding.name] @ located binding) in
        use bindings "list" values ["item", item] :: walk ((binding.name, id) :: bindings) children
  in
  `Assoc ["model", `Assoc (("name", `String model.name) :: located model);
          "type_check", `String "deferred_to_ocaml";
          "uses", `List (walk ["model", 0] nodes)]

let print_inspection result =
  let ok, payload = match result with
    | Ok data -> true, ("data", data)
    | Error error -> false, ("error", error)
  in
  let envelope = `Assoc ["schema_version", `Int 1; "operation", `String "template:inspect";
                         "ok", `Bool ok; payload] in
  print_endline (Yojson.Basic.to_string envelope)

let diagnostic_name filename =
  let basename = Filename.basename filename in
  if String.length basename <= 128 &&
     String.for_all (fun c -> ident_char c || c = '.' || c = '-') basename
  then basename else "template"

let report mode code message position =
  (match mode with
   | `Inspect ->
       let fields = ["code", `String code; "message", `String message] in
       print_inspection (Error (`Assoc (fields @ Option.fold ~none:[] ~some:json_location position)))
   | `Compile name ->
       let line, column = Option.value ~default:(1, 1) position in
       Printf.eprintf "%s:%d:%d: %s\n" name line column message);
  exit 2

let run mode filename =
  match read filename with
  | exception Invalid (_, message) -> report mode "invalid_template" message (Some (1, 1))
  | exception Sys_error _ -> report mode "input_unreadable" "template could not be read" None
  | text ->
      let src = {text; pos = 0; nodes = 0} in
      match parse src with
      | exception Invalid (pos, message) ->
          report mode "invalid_template" message (Some (location src pos))
      | model, nodes ->
          match mode with
          | `Compile name -> print_string (emit name src model nodes)
          | `Inspect -> print_inspection (Ok (inspect src model nodes))

let usage = {|Usage: framework-view-compile TEMPLATE
       framework-view-compile --inspect --json TEMPLATE
       framework-view-compile --help=plain|}

let help = usage ^ {|

Compile a template to OCaml on stdout, or inspect its model fields and rendering
contexts as versioned JSON. Build the generated view to check OCaml field types.
Use -- before a filename to compile a file named like a help option.|}

let () =
  match Array.to_list Sys.argv with
  | [_; ("-h" | "--help" | "--help=plain")] -> print_endline help
  | [_; filename] | [_; "--"; filename] -> run (`Compile (diagnostic_name filename)) filename
  | [_; "--inspect"; "--json"; filename] -> run `Inspect filename
  | _ :: "--inspect" :: "--json" :: _ ->
      report `Inspect "invalid_arguments" "inspection requires one template file" None
  | _ -> prerr_endline usage; exit 2
