module R = Caqti.Template.Row_type

type epoch_ms = int64
type enum_definition = {name:string;version:int;labels:string list;max_bytes:int}
type kind = Int | Int32 | Int64 | Epoch_ms | Bool | Text of int | Jsonb of int | Json_key | Enum of enum_definition
type descriptor = { kind : kind; nullable : bool }
type 'a scalar = { accepts : 'a -> bool; scalar_shape : 'a Cursor_value.t; codec : 'a R.t; descriptor : descriptor; schema_literal : 'a -> string option }
type 'a t = { shape : 'a Cursor_value.t; row_codec : 'a R.t; descriptors : descriptor list }

let base ?(accepts=fun _ -> true) codec kind scalar_shape render =
  {accepts; scalar_shape; codec; descriptor = {kind; nullable = false}; schema_literal = (fun value -> Some (render value))}
let int = base R.int Int Cursor_value.Int string_of_int
let int32 = base R.int32 Int32 Cursor_value.Int32 Int32.to_string
let int64 = base R.int64 Int64 Cursor_value.Int64 Int64.to_string
let bool = base R.bool Bool Cursor_value.Bool (function true -> "TRUE" | false -> "FALSE")

(* Use an explicit PostgreSQL escape string and ASCII-only SQL source. Unicode
   escapes are interpreted by the server independently of the client encoding. *)
let quote_text text =
  if not (String.is_valid_utf_8 text) then invalid_arg "schema text literal requires valid UTF-8";
  let buf = Buffer.create (String.length text + 3) in
  Buffer.add_string buf "E'";
  let rec append i =
    if i < String.length text then begin
      let decoded = String.get_utf_8_uchar text i in
      let n = Uchar.to_int (Uchar.utf_decode_uchar decoded) in
      (match n with
       | 39 -> Buffer.add_string buf "''"
       | 92 -> Buffer.add_string buf "\\\\"
       | n when n >= 32 && n <= 126 -> Buffer.add_char buf (Char.chr n)
       | n -> Printf.bprintf buf "\\U%08x" n);
      append (i + Uchar.utf_decode_length decoded)
    end in
  append 0;
  Buffer.add_char buf '\'';
  Buffer.contents buf

let text ?(max_bytes = 4096) () =
  if max_bytes < 1 || max_bytes > 65536 then invalid_arg "text byte bound must be 1..65536";
  let accepts value = String.length value <= max_bytes && not (String.contains value '\000') && String.is_valid_utf_8 value in
  let check value = if accepts value then Ok value else Error "invalid bounded text" in
  base ~accepts (R.custom ~encode:check ~decode:check R.string) (Text max_bytes) (Cursor_value.Text max_bytes) (fun value ->
    match check value with Ok text -> quote_text text | Error message -> invalid_arg message)
let jsonb ?(max_bytes = 4096) () =
  if max_bytes < 1 || max_bytes > Jsonb.maximum_bytes then invalid_arg "JSONB byte bound must be 1..65535";
  let fits text = String.length text <= max_bytes in
  let accepts value = fits (Jsonb.to_string value) in
  let encode value =
    let text = Jsonb.to_string value in
    if fits text then Ok text else Error "invalid bounded JSONB" in
  let decode text =
    if not (fits text) then Error "invalid bounded JSONB" else
    Result.map_error (fun _ -> "invalid bounded JSONB") (Jsonb.of_string text) in
  base ~accepts (R.custom ~encode ~decode R.string) (Jsonb max_bytes) (Cursor_value.Jsonb max_bytes)
    (fun value -> match encode value with
       | Ok text -> quote_text text ^ "::pg_catalog.jsonb"
       | Error message -> invalid_arg message)

module Enum = struct
  type 'brand t = enum_definition
  type 'brand value = {definition:enum_definition;label:string}

  let valid_label label =
    String.length label >= 1 && String.length label <= 64 &&
    String.for_all (function 'a'..'z' | '0'..'9' | '_' -> true | _ -> false) label

  let make ~name ~version first rest =
    if not (valid_label name) || version < 1 || version > 65535 ||
       List.compare_length_with rest 31 > 0 ||
       not (List.for_all valid_label (first :: rest))
    then Error Error.Invalid_config
    else
      let labels = List.sort_uniq String.compare (first :: rest) in
      if List.length labels <> 1 + List.length rest then Error Error.Invalid_config
      else Ok {name;version;labels;max_bytes=List.fold_left (fun n s -> max n (String.length s)) 0 labels}

  let accepts definition value = definition = value.definition
  let of_storage definition label =
    if String.length label <= definition.max_bytes && List.mem label definition.labels
    then Ok {definition;label}
    else Error Error.Invalid_data
  let to_storage value = value.label

  let scalar definition =
    let identity = String.concat "/" (definition.name :: string_of_int definition.version :: definition.labels) in
    let encode value =
      if accepts definition value then Ok (to_storage value) else Error "invalid enum brand" in
    let decode label =
      Result.map_error (fun _ -> "invalid enum label") (of_storage definition label) in
    base ~accepts:(accepts definition) (R.custom ~encode ~decode R.string) (Enum definition)
      (Cursor_value.Mapped (identity,Cursor_value.Text definition.max_bytes,encode,decode))
      (fun value -> match encode value with
        | Ok label -> quote_text label
        | Error message -> invalid_arg message)
end

let json_key =
  let encode value = Ok (Jsonb.key_to_string value) in
  let decode text = Result.map_error (fun _ -> "invalid JSONB key") (Jsonb.key_of_string text) in
  base (R.custom ~encode ~decode R.string) Json_key Cursor_value.Json_key
    (fun value -> quote_text (Jsonb.key_to_string value))

let maximum_epoch_ms = 253402300799999L
let checked_epoch_ms value =
  if value < 0L || value > maximum_epoch_ms then Error Error.Invalid_data else Ok value
let epoch_ms =
  let check value = Result.map_error (fun _ -> "invalid epoch milliseconds") (checked_epoch_ms value) in
  base ~accepts:(fun t -> Result.is_ok (checked_epoch_ms t)) (R.custom ~encode:check ~decode:check R.int64) Epoch_ms (Cursor_value.Epoch maximum_epoch_ms) (fun value ->
    match check value with Ok ms -> Int64.to_string ms | Error message -> invalid_arg message)
let option value =
  if value.descriptor.nullable then invalid_arg "nested SQL scalar options are not supported";
  {scalar_shape = Cursor_value.Option value.scalar_shape; codec = R.option value.codec; accepts=Option.fold ~none:true ~some:value.accepts; descriptor = {value.descriptor with nullable = true};
   schema_literal = (fun optional -> Option.bind optional value.schema_literal)}
let scalar value = {shape = value.scalar_shape; row_codec = R.redacted value.codec; descriptors = [value.descriptor]}
let unit = {shape = Cursor_value.Unit; row_codec = R.unit; descriptors = []}
let pair a b = {shape = Cursor_value.Pair (a.shape,b.shape); row_codec = R.t2 a.row_codec b.row_codec; descriptors = a.descriptors @ b.descriptors}

module Adapter = struct
 type nonrec descriptor = descriptor
 let cursor_shape t = Cursor_value.describe t.shape
 let cursor_encode ~limit t = Cursor_value.encode ~limit t.shape
 let cursor_decode ~limit t = Cursor_value.decode ~limit t.shape
 let cursor_max_size t = Cursor_value.max_size t.shape
 let epoch_ms = epoch_ms
 let of_epoch_ms = checked_epoch_ms
 let to_epoch_ms value = value
 let maximum_epoch_ms = maximum_epoch_ms
 let is_time scalar = scalar.descriptor.kind = Epoch_ms
 let accepts scalar value = scalar.accepts value
 let caqti value = value.row_codec
 let width value = List.length value.descriptors
 let schema_literal scalar value = scalar.schema_literal value
 let descriptor value = value.descriptor
 let descriptors value = value.descriptors
 let wire_bytes value = match value.descriptor.kind with
   | Int | Int32 | Int64 | Epoch_ms -> 24
   | Bool -> 8
   | Text bytes -> (bytes + 1) * 4 + 8
   | Enum definition -> (definition.max_bytes + 1) * 4 + 8
   | Jsonb bytes -> bytes + 8
   | Json_key -> (Jsonb.key_max_bytes + 1) * 4 + 8
 let ddl value = match value.descriptor.kind with
   | Int | Int64 | Epoch_ms -> "BIGINT"
   | Int32 -> "INTEGER"
   | Bool -> "BOOLEAN"
   | Text _ | Json_key | Enum _ -> "TEXT"
   | Jsonb _ -> "JSONB"
 let nullable value = value.descriptor.nullable
 let text_bound value = match value.descriptor.kind with
   | Int | Int32 | Int64 | Epoch_ms | Bool | Jsonb _ -> None
   | Text bytes -> Some bytes
   | Json_key -> Some Jsonb.key_max_bytes
   | Enum definition -> Some definition.max_bytes
 let jsonb_bound value = match value.descriptor.kind with
   | Jsonb bytes -> Some bytes
   | Int | Int32 | Int64 | Epoch_ms | Bool | Text _ | Json_key | Enum _ -> None
 let enum_literals value = match value.descriptor.kind with
   | Enum definition -> Some (List.map quote_text definition.labels)
   | Int | Int32 | Int64 | Epoch_ms | Bool | Text _ | Json_key | Jsonb _ -> None
 let projection value sql = match jsonb_bound value, text_bound value with
   | Some bytes, _ ->
       let input = Printf.sprintf "CAST(%s AS TEXT)" sql in
       Printf.sprintf "(CASE WHEN pg_catalog.octet_length(%s) > %d THEN '!' ELSE %s END)" input bytes input
   | _, Some bytes -> Printf.sprintf "left(%s, %d)" sql (bytes + 1)
   | None, None ->
       (* PostgreSQL can include the entire input in a cast error. Bound the
          input to the cast and use a fixed failing value for oversized text. *)
       let input = Printf.sprintf "CAST(%s AS TEXT)" sql in
       Printf.sprintf "CAST(CASE WHEN pg_catalog.octet_length(%s) > %d THEN 'scalar is too long' ELSE %s END AS %s)"
         input (wire_bytes value) input (ddl value)
end
