type segment = Field of string | Index of int
type reason = Malformed | Byte_limit | Depth_limit | Node_limit | Width_limit | String_limit
  | Duplicate_field | Unknown_field | Missing | Wrong_type | Invalid_value | Unknown_tag
type error = {path : segment list; reason : reason}
type limits = {bytes:int; depth:int; nodes:int; width:int; string_bytes:int}
let range maximum n = n >= 0 && n <= maximum
let limits ?(bytes=65536) ?(depth=16) ?(nodes=1024) ?(width=64) ?(string_bytes=4096) () =
  if not (range 65536 bytes && range 32 depth && range 4096 nodes && range 256 width && range 65536 string_bytes)
  then invalid_arg "invalid JSON limits";
  {bytes;depth;nodes;width;string_bytes}
let defaults = limits ()
type value = Null | Bool of bool | Text of string | Number of string | Array of value list | Object of (string * value) list
type shape =
  | Leaf
  | Record of (string * shape) list
  | Sequence of shape
  | Tagged of string * (string * (string * shape) list) list
type 'a t = {
  read_value : segment list -> value -> ('a,error) result;
  shape : shape;
}
type 'a fields = {
  members : (string * shape) list;
  read : segment list -> (string * value) list -> ('a,error) result;
}
let leaf read_value = {read_value; shape=Leaf}
let fail path reason = Error {path=List.rev path;reason}
module Names = Set.Make(String)
exception Rejected of error
let reject path reason = raise (Rejected {path=List.rev path;reason})

(* Jsonm's numeric lexeme is a float. Keep a second forward-only byte cursor
   for number spellings so neither precision nor integer syntax passes through
   a floating-point conversion. Jsonm checks quoted strings and structure. *)
let digit = function '0'..'9' -> true | _ -> false
let number_reader text =
  let length = String.length text and offset = ref 0 in
  let peek () = if !offset < length then text.[!offset] else '\000' in
  let advance () = incr offset in
  let take c = if peek () = c then (advance ();true) else false in
  let rec quoted () = match peek () with
    | _ when !offset = length -> ()
    | '\\' -> offset := min length (!offset+2); quoted ()
    | '"' -> advance ()
    | _ -> advance (); quoted () in
  let rec seek () = match peek () with
    | _ when !offset = length -> ()
    | '"' -> advance (); quoted (); seek ()
    | '-' | '0'..'9' -> ()
    | _ -> advance (); seek () in
  let digits path =
    if not (digit (peek ())) then reject path Malformed;
    while digit (peek ()) do advance () done in
  fun path ->
    seek (); let start = !offset in
    ignore (take '-');
    if not (take '0') then digits path;
    if take '.' then digits path;
    if take 'e' || take 'E' then (if not (take '+') then ignore (take '-'); digits path);
    if !offset < length && not (List.mem (peek ()) [' ';'\n';'\r';'\t';',';']';'}']) then reject path Malformed;
    String.sub text start (!offset-start)

let parse limits text =
  if String.length text > limits.bytes then reject [] Byte_limit;
  let decoder = Jsonm.decoder ~encoding:`UTF_8 (`String text) and number = number_reader text in
  let nodes = ref 0 in
  let token path = match Jsonm.decode decoder with
    | `Lexeme lexeme -> Some lexeme | `End -> None | `Error _ | `Await -> reject path Malformed in
  let string path s = if String.length s > limits.string_bytes then reject path String_limit else s in
  let rec value path depth lexeme =
    incr nodes; if !nodes > limits.nodes then reject path Node_limit;
    match lexeme with
    | Some `Null -> Null | Some (`Bool b) -> Bool b | Some (`String s) -> Text (string path s)
    | Some (`Float _) -> Number (number path)
    | Some (`As | `Os) when depth >= limits.depth -> reject path Depth_limit
    | Some `As -> array path (depth+1) 0 []
    | Some `Os -> members path (depth+1) 0 Names.empty []
    | _ -> reject path Malformed
  and array path depth index acc =
    match token (Index index::path) with
    | Some `Ae -> Array (List.rev acc)
    | _ when index >= limits.width -> reject path Width_limit
    | next -> let item = value (Index index::path) depth next in array path depth (index+1) (item::acc)
  and members path depth count seen acc =
    match token path with
    | Some `Oe -> Object (List.rev acc)
    | Some (`Name _) when count >= limits.width -> reject path Width_limit
    | Some (`Name name) ->
      let name = string path name in
      let at = Field name::path in
      if Names.mem name seen then reject at Duplicate_field;
      let item = value at depth (token at) in
      members path depth (count+1) (Names.add name seen) ((name,item)::acc)
    | _ -> reject path Malformed in
  let root = value [] 0 (token []) in
  match token [] with None -> root | Some _ -> reject [] Malformed

let string ?(min_bytes=0) ~max_bytes () =
  if not (range 65536 max_bytes && range max_bytes min_bytes) then invalid_arg "invalid string bounds";
  leaf (fun path -> function
    | Text s when String.length s >= min_bytes && String.length s <= max_bytes -> Ok s
    | Text _ -> fail path Invalid_value | _ -> fail path Wrong_type)
let utf8_string ?min_scalars ~max_scalars ~max_bytes () =
  if not (range 65536 max_bytes) then invalid_arg "invalid JSON string byte bound";
  let decode = Validation.utf8_string ?min_scalars ~max_scalars ~max_bytes () in
  leaf (fun path -> function
    | Text value -> Result.map_error (fun _ -> {path=List.rev path; reason=Invalid_value}) (decode value)
    | _ -> fail path Wrong_type)
let choice choices = leaf (fun path -> function
  | Text value -> (match Validation.choice choices value with
      | Ok result -> Ok result | Error _ -> fail path Invalid_value)
  | _ -> fail path Wrong_type)
let boolean = leaf (fun path -> function Bool b -> Ok b | _ -> fail path Wrong_type)
let number_lexeme = leaf (fun path -> function Number n -> Ok n | _ -> fail path Wrong_type)
let int64 ~min ~max =
  if min > max then invalid_arg "invalid integer bounds";
  leaf (fun path -> function
    | Number n when String.exists (function '.'|'e'|'E' -> true | _ -> false) n -> fail path Wrong_type
    | Number n -> (match Int64.of_string_opt n with Some v when v >= min && v <= max -> Ok v | _ -> fail path Invalid_value)
    | _ -> fail path Wrong_type)
let nullable decoder = {decoder with
  read_value=(fun path -> function Null -> Ok None | v -> Result.map Option.some (decoder.read_value path v))}
let list ?(min_items=0) ~max_items decoder =
  if not (range 256 max_items && range max_items min_items) then invalid_arg "invalid array bounds";
  let rec items path index acc = function
    | [] -> Ok (List.rev acc)
    | v::rest -> Result.bind (decoder.read_value (Index index::path) v) (fun a -> items path (index+1) (a::acc) rest) in
  let read_value path = function
    | Array vs when List.compare_length_with vs min_items < 0 || List.compare_length_with vs max_items > 0 -> fail path Invalid_value
    | Array vs -> items path 0 [] vs | _ -> fail path Wrong_type in
  {read_value; shape=Sequence decoder.shape}
let distinct_list (type k) ?min_items ~max_items ~key ~(compare:k -> k -> int) decoder =
  let module Keys = Set.Make(struct type t = k let compare = compare end) in
  let values = list ?min_items ~max_items decoder in
  {values with read_value=(fun path input ->
    Result.bind (values.read_value path input) (fun decoded ->
      let rec check index seen = function
        | [] -> Ok decoded
        | value :: rest ->
            let next = Keys.add (key value) seen in
            if next == seen then fail (Index index :: path) Invalid_value
            else check (index + 1) next rest in
      check 0 Keys.empty decoded))}

let dictionary ?(min_items=0) ~max_items decoder =
  if not (range 256 max_items && range max_items min_items) then invalid_arg "invalid object bounds";
  let rec entries path acc = function
    | [] -> Ok (List.rev acc)
    | (key,value)::rest ->
        Result.bind (decoder.read_value (Field key::path) value) (fun value ->
          entries path ((key,value)::acc) rest) in
  leaf (fun path -> function
    | Object fields when List.compare_length_with fields min_items < 0 ||
                         List.compare_length_with fields max_items > 0 -> fail path Invalid_value
    | Object fields -> entries path [] fields
    | _ -> fail path Wrong_type)

let refine f decoder = {decoder with read_value=(fun path value ->
  Result.bind (decoder.read_value path value) (fun a ->
    match f a with Some b -> Ok b | None -> fail path Invalid_value))}
let name s =
  if s = "" || String.length s > 256 || not (String.is_valid_utf_8 s) then invalid_arg "invalid schema name"
let required key decoder =
  name key; {members=[key, decoder.shape]; read=(fun path fields -> let at = Field key::path in
    match List.assoc_opt key fields with None -> fail at Missing | Some v -> decoder.read_value at v)}
let optional key decoder =
  name key; {members=[key, decoder.shape]; read=(fun path fields -> match List.assoc_opt key fields with
    | None -> Ok None | Some v -> Result.map Option.some (decoder.read_value (Field key::path) v))}
let pure a = {members=[];read=(fun _ _ -> Ok a)}
let map f schema = {schema with read=(fun path fields -> Result.map f (schema.read path fields))}
let map2 f a b =
  let members = a.members @ b.members in
  if List.compare_length_with members 256 > 0 ||
     List.exists (fun (name, _) -> List.mem_assoc name b.members) a.members
  then invalid_arg "duplicate or oversized record schema";
  {members; read=(fun path fields -> Result.bind (a.read path fields) (fun x -> Result.map (f x) (b.read path fields)))}
let declares_field schema name = List.mem_assoc name schema.members
let declares_path schema path =
  let rec declares members = function
    | [] -> false
    | [name] -> List.mem_assoc name members
    | name :: rest -> match List.assoc_opt name members with
      | Some (Record children) -> declares children rest
      | _ -> false in
  declares schema.members path
let refine_field ~field refine schema =
  if not (declares_field schema field) then invalid_arg "undeclared validation field";
  {schema with read=(fun path fields -> Result.bind (schema.read path fields) (fun value ->
    match refine value with Some result -> Ok result | None -> fail (Field field::path) Invalid_value))}
let record schema path fields =
  match List.find_opt (fun (key,_) -> not (declares_field schema key)) fields with
  | Some (key,_) -> fail (Field key::path) Unknown_field | None -> schema.read path fields
let object_ schema = {
  shape=Record schema.members;
  read_value=(fun path -> function Object fields -> record schema path fields | _ -> fail path Wrong_type);
}
let tagged ~tag branches =
  name tag;
  if branches=[] || List.compare_length_with branches 64 > 0 then invalid_arg "invalid tag count";
  let tags = List.map (fun (label,schema) ->
    name label; if declares_field schema tag then invalid_arg "tag is reserved"; label) branches in
  if List.length tags <> List.length (List.sort_uniq String.compare tags) then invalid_arg "duplicate tag";
  let read_value path = function
    | Object fields ->
      let at = Field tag::path in
      (match List.assoc_opt tag fields with
       | None -> fail at Missing
       | Some (Text label) -> (match List.assoc_opt label branches with
          | None -> fail at Unknown_tag | Some schema -> record schema path (List.remove_assoc tag fields))
       | Some _ -> fail at Wrong_type)
    | _ -> fail path Wrong_type in
  {read_value; shape=Tagged (tag, List.map (fun (label,schema) -> label,schema.members) branches)}

let decode ?(limits=defaults) decoder text =
  try decoder.read_value [] (parse limits text) with Rejected error -> Error error

module Diagnostic = struct
  type t = error
  let path diagnostic = diagnostic.path
  let reason diagnostic = diagnostic.reason
  let pointer diagnostic =
    let buffer = Buffer.create 64 in
    List.iter (fun segment ->
      Buffer.add_char buffer '/';
      match segment with
      | Index index -> Buffer.add_string buffer (string_of_int index)
      | Field name -> String.iter (function
          | '~' -> Buffer.add_string buffer "~0"
          | '/' -> Buffer.add_string buffer "~1"
          | c -> Buffer.add_char buffer c) name) diagnostic.path;
    Buffer.contents buffer
end

let declared_path shape value path =
  let member name = function
    | Some (Object fields) -> List.assoc_opt name fields
    | _ -> None in
  let rec project shape value path =
    match shape, path with
    | Record fields, Field name :: rest ->
        (match List.find_opt (fun (field,_) -> String.equal field name) fields with
         | Some (field,child) -> Field field :: project child (member field value) rest
         | None -> [])
    | Sequence child, Index index :: rest ->
        let item = match value with Some (Array values) -> List.nth_opt values index | _ -> None in
        Index index :: project child item rest
    | Tagged (tag,_), Field name :: _ when String.equal tag name -> [Field tag]
    | Tagged (tag,branches), _ ->
        (match member tag value with
         | Some (Text label) ->
             (match List.assoc_opt label branches with
              | Some fields -> project (Record fields) value path
              | None -> [])
         | _ -> [])
    | _ -> [] in
  project shape value path

let decode_detailed ?(limits=defaults) decoder text =
  let diagnostic value error =
    {error with path=declared_path decoder.shape value error.path} in
  match parse limits text with
  | exception Rejected error -> Error (diagnostic None error)
  | value -> Result.map_error (diagnostic (Some value)) (decoder.read_value [] value)

let validate ?(limits=defaults) ~string ~number text =
  let rec check path = function
    | Null | Bool _ -> ()
    | Text s -> if not (string s) then reject path Invalid_value
    | Number s -> if not (number s) then reject path Invalid_value
    | Array values -> List.iteri (fun i value -> check (Index i::path) value) values
    | Object fields -> List.iter (fun (name,value) ->
        let path = Field name::path in
        if not (string name) then reject path Invalid_value;
        check path value) fields in
  try
    if String.length text > limits.bytes then reject [] Byte_limit;
    if not (String.is_valid_utf_8 text) then reject [] Malformed;
    check [] (parse limits text);
    Ok ()
  with Rejected error -> Error error
