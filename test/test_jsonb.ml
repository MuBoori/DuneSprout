open Framework_db

let () =
  let source = {| { "literal": "λ", "amount": 12345678901234567890123.500 } |} in
  let value = Result.get_ok (Jsonb.of_string source) in
  assert (Jsonb.to_string value = source);
  List.iter (fun bad -> assert (Jsonb.of_string bad = Error Error.Invalid_data))
    ["\239\187\191{}"; {|{"a":1,"\u0061":2}|}; {|{"x":"\u0000"}|}; {|{"\u0000":1}|}; "1e100000"; "01"; "[1,]";
     "\255"; String.make 65536 ' '; String.make 17 '[' ^ "0" ^ String.make 17 ']'];
  let codec = Sql_type.scalar (Sql_type.jsonb ~max_bytes:128 ()) in
  let contents = Result.get_ok (Sql_type.Adapter.cursor_encode ~limit:256 codec value) in
  assert (Sql_type.Adapter.cursor_decode ~limit:256 codec contents = Ok value);
  assert (Sql_type.Adapter.cursor_decode ~limit:256 codec "\000\001!" = Error Error.Invalid_data);
  let table = Query.table "versioned_jsonb_check" in
  let id = Query.Key.identity (Query.column table "id" Sql_type.int64) in
  let model = Relation.public id and history = Schema.Model_v1.declare table in
  ignore (Versioned_model.declare model ~history ~field:(Query.column table "body" (Sql_type.jsonb ())));
  ignore (Versioned_model.declare model ~history
    ~field:(Query.column table "optional_body" (Sql_type.option (Sql_type.jsonb ()))))
