module Original = Framework_core.Json_api
module J = struct
 include Original
 let selected_hint = if Array.length Sys.argv = 3 && Sys.argv.(1) = "--corpus-hint"
   then Some (int_of_string Sys.argv.(2)) else None
 let collection ?max_bytes ?fields ?include_ ?links resource rows =
   match selected_hint with
   | None -> Original.collection ?max_bytes ?fields ?include_ ?links resource rows
   | Some size_hint -> Original.collection_with_size_hint ~size_hint ?max_bytes ?fields ?include_ ?links resource rows
 let one ?max_bytes ?fields ?include_ resource row =
   match selected_hint with
   | None -> Original.one ?max_bytes ?fields ?include_ resource row
   | Some size_hint -> Original.one_with_size_hint ~size_hint ?max_bytes ?fields ?include_ resource row
end
let ok = Result.get_ok
let body = function Ok d -> J.body d | Error _ -> failwith "expected document"
let scalar = ok (J.resource ~type_:"values" ~id:(fun _ -> "1") [J.attribute "value" Fun.id])
let check value literal =
  let actual = body (J.one scalar value) in
  let expected = "{\"data\":{\"type\":\"values\",\"id\":\"1\",\"attributes\":{\"value\":" ^ literal ^ "}}}" in
  if actual <> expected then failwith (Printf.sprintf "expected %S, got %S" expected actual)

let () =
  check J.Null "null"; check (J.Bool false) "false";
  check (J.Int Int64.min_int) "-9223372036854775808";
  check (J.Int Int64.max_int) "9223372036854775807";
  List.iter (fun literal -> check (J.Int (Int64.of_string literal)) literal)
    ["-4611686018427387905";"-4611686018427387904";"4611686018427387903";"4611686018427387904";
     "-1000000000";"-100";"-10";"-9";"-1";"0";"1";"9";"10";"99";"100";"1000000000"];
  check (J.String "\000\001\002\003\004\005\006\007\b\t\n\011\012\r\014\015\016\017\018\019\020\021\022\023\024\025\026\027\028\029\030\031")
    {|"\u0000\u0001\u0002\u0003\u0004\u0005\u0006\u0007\u0008\u0009\n\u000B\u000C\u000D\u000E\u000F\u0010\u0011\u0012\u0013\u0014\u0015\u0016\u0017\u0018\u0019\u001A\u001B\u001C\u001D\u001E\u001F"|};
  check (J.String "\"\\/\127") "\"\\\"\\\\/\127\"";
  check (J.String "λ العربية 😀 \194\128\223\191\224\160\128\239\191\191\240\144\128\128\244\143\191\191\226\128\168\226\128\169")
    "\"λ العربية 😀 \194\128\223\191\224\160\128\239\191\191\240\144\128\128\244\143\191\191\226\128\168\226\128\169\"";
  List.iter (fun text -> assert (J.one scalar (J.String text) = Error J.Invalid_value))
    ["\128";"\192\128";"\194";"\224\128\128";"\237\160\128";"\240\128\128\128";"\244\144\128\128";"\245\128\128\128";"\255";"valid\226\130"; String.make 4097 'x'];
  ignore (body (J.one scalar (J.String (String.make 4096 '\000'))))

type row = { id : string; text : string; number : int64; mode : int }
let calls = ref []
let record label row = calls := (label ^ ":" ^ row.id) :: !calls
let url = ok (Framework_core.Safe_url.of_string "/local")
let leaf = ok (J.resource ~type_:"leaves"
  ~id:(fun row -> record "leaf-id" row; "leaf")
  [J.attribute "text" (fun row -> record "leaf-text" row; J.String row.text)])
let child = ok (J.resource ~type_:"children"
  ~id:(fun row -> record "child-id" row; "child") [
    J.attribute "text" (fun row -> record "child-text" row; J.String row.text);
    J.include_to_one "leaf" leaf (fun row -> record "leaf" row; J.Loaded row)])
let resource = ok (J.resource ~type_:"items" ~nested_includes:["child.leaf"]
  ~id:(fun row -> record "id" row; row.id)
  ~self:(fun row -> record "self" row; if row.mode mod 2 = 0 then Some url else None) [
    J.attribute "text" (fun row -> record "text" row; J.String row.text);
    J.relationship "owner" ~type_:"people"
      ~self:(fun row -> record "owner-link" row; Some url)
      (fun row -> record "owner" row; match row.mode mod 4 with
       | 0 -> J.Unrequested | 1 -> J.Absent | 2 -> J.Present row.text | _ -> J.Present "owner");
    J.attribute "number" (fun row -> record "number" row; J.Int row.number);
    J.relationship_to_many "tags" ~type_:"tags"
      (fun row -> record "tags" row; if row.mode mod 3 = 0 then J.Many_unrequested
        else J.Many (if row.mode mod 3 = 1 then ["a";"b"] else ["a";"a"]));
    J.include_to_one "child" child (fun row -> record "child" row;
      if row.mode mod 2 = 0 then J.Loaded row else J.Not_loaded)])
let fields = ok (J.fieldset resource ["text";"number"])
let include_ = ok (J.includes resource ["child.leaf"])
let foreign = ok (J.fieldset (ok (J.resource ~type_:"other" ~id:(fun row -> row.id) [])) [])
let hex text = String.concat "" (List.init (String.length text) (fun i -> Printf.sprintf "%02x" (Char.code text.[i])))
let encoded = function
 | Ok document -> "ok:" ^ hex (J.body document)
 | Error J.Invalid_declaration -> "declaration"
 | Error J.Invalid_fieldset -> "fieldset"
 | Error J.Invalid_value -> "value"
 | Error J.Output_limit -> "limit"
let run selection bound rows =
 calls := [];
 let result = match selection with
 | 0 -> J.collection ~max_bytes:bound resource rows
 | 1 -> J.collection ~max_bytes:bound ~fields resource rows
 | 2 -> J.collection ~max_bytes:bound ~include_ resource rows
 | 3 -> J.collection ~max_bytes:bound ~fields:foreign resource rows
 | _ -> J.one ~max_bytes:bound resource (List.hd rows) in
 result, String.concat ";" (List.rev !calls)
let corpus () =
 let rng = Random.State.make [|2026;12;5|] in
 let texts = [""; "plain"; "\"\\\n"; "λ😀"; "\000";"\255";"\194";String.make 4096 '\000';String.make 4097 'x'] @
   List.init 60 (fun i -> String.init (Random.State.int rng 40) (fun _ -> Char.chr (Random.State.int rng (if i mod 2 = 0 then 128 else 256)))) in
 List.iteri (fun case text ->
  let row = {id=(if case mod 13 = 0 then "" else if case mod 17 = 0 then "\127" else "1");text;
    number=(if case mod 2 = 0 then Int64.min_int else Int64.max_int);mode=case mod 8} in
  for selection = 0 to 4 do
   let rows = if case mod 7 = 0 then [row;row] else [row;{row with id="2"}] in
   let full,_ = run selection 262144 rows in
   let size = match full with Ok d -> String.length (J.body d) | Error _ -> 400 in
   let bounds = if size < 1200 then List.init (size+1) ((+) 1)
    else [1;7;8;9;10;11;32;64;128;256;1024;size-1;size;size+1] in
   List.iter (fun bound ->
    let result,trace = run selection bound rows in
    Printf.printf "%d,%d,%d %s %s\n" case selection bound (encoded result) (hex trace)) (262144::bounds)
  done) texts
let () = if (Array.length Sys.argv = 2 && Sys.argv.(1) = "--corpus") ||
 (Array.length Sys.argv = 3 && Sys.argv.(1) = "--corpus-hint") then corpus ()
 else print_endline "JSON encoder escape, Unicode and integer regression tests passed."
