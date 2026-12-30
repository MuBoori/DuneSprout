module J = Framework_core.Structured_json
let f = J.required
let s = J.string ~max_bytes:64 ()
let integer = J.int64 ~min:Int64.min_int ~max:Int64.max_int
let list = J.list ~max_items:3 integer
let choice = J.tagged ~tag:"kind" [
  "empty",J.pure [];
  "items",f "values" list]
let field name = J.Field name
let value decoder wire expected = assert (J.decode decoder wire = Ok expected)
let error ?limits decoder wire path reason =
  assert (J.decode ?limits decoder wire = Error {J.path;reason})
let invalid f = match f () with exception Invalid_argument _ -> () | _ -> failwith "invalid declaration accepted"
let () =
  invalid (fun () -> J.limits ~nodes:4097 ());
  invalid (fun () -> J.map2 (fun _ _ -> ()) (f "x" s) (f "x" integer));
  invalid (fun () -> J.tagged ~tag:"kind" ["x",f "kind" s]);
  invalid (fun () -> J.tagged ~tag:"kind" ["x",J.pure (); "x",J.pure ()]);
  let bounds = J.map2 (fun first last -> first,last) (f "first" integer) (f "last" integer) in
  let ordered = J.refine_field ~field:"last" (fun (first,last) ->
    if first <= last then Some (first,last) else None) bounds in
  let windows = J.list ~max_items:2 (J.object_ ordered) in
  value windows {|[{"last":4,"first":4}]|} [4L,4L];
  error windows {|[{"first":0,"last":1},{"first":4,"last":1}]|} [J.Index 1;field "last"] J.Invalid_value;
  error windows {|[{"first":2,"last":null}]|} [J.Index 0;field "last"] J.Wrong_type;
  invalid (fun () -> J.refine_field ~field:"absent" Option.some bounds);
  let unicode = J.utf8_string ~min_scalars:1 ~max_scalars:2 ~max_bytes:6 () in
  value unicode {|"λ\uD83D\uDE00"|} "λ😀";
  error unicode {|"😀😀"|} [] J.Invalid_value;
  error (J.object_ (f "title" unicode)) {|{"title":"abc"}|} [field "title"] J.Invalid_value;
  let numeric = J.object_ (J.map2 (fun a b -> a,b) (f "a2" s) (f "b3" J.number_lexeme)) in
  value numeric {|{"a2":"skip -9, \"6","b3":-0.01e-23}|} ("skip -9, \"6","-0.01e-23");
  let optional = J.object_ (J.optional "x" (J.nullable s)) in
  value optional "{}" None; value optional {|{"x":null}|} (Some None);
  value optional {|{"x":""}|} (Some (Some ""));
  error (J.object_ (f "x" s)) "{}" [field "x"] J.Missing;
  error (J.object_ (f "x" s)) {|{"x":null}|} [field "x"] J.Wrong_type;
  value choice {|{"values":[9007199254740993,-9223372036854775808],"kind":"items"}|}
    [9007199254740993L;Int64.min_int];
  value choice {|{"kind":"empty"}|} [];
  error choice {|{"kind":"empty","values":[]}|} [field "values"] J.Unknown_field;
  error choice {|{"kind":false}|} [field "kind"] J.Wrong_type;
  error choice {|{"kind":"unknown"}|} [field "kind"] J.Unknown_tag;
  error choice {|{"kind":"items","values":[1,"2"]}|} [field "values";J.Index 1] J.Wrong_type;
  error choice {|{"kind":"items","values":[1,2,3,4]}|} [field "values"] J.Invalid_value;
  error choice {|{"kind":"empty","k\u0069nd":"items"}|} [field "kind"] J.Duplicate_field;
  error integer "9223372036854775808" [] J.Invalid_value;
  List.iter (fun wire -> error integer wire [] J.Wrong_type) ["1.0";"1e0";"1.000000000000000000001"];
  List.iter (fun wire -> error integer wire [] J.Malformed)
    ["01";"-01";"0x10";"0_1";"1.";"1e";"+1";"nan";"1 true";"/*x*/1"];
  value J.number_lexeme "1.0000000000000000000000001e+0008" "1.0000000000000000000000001e+0008";
  value s {|"\uD83D\uDE00"|} "😀";
  error s {|"\uD800"|} [] J.Malformed;
  error s ("\"" ^ String.make 1 (Char.chr 255) ^ "\"") [] J.Malformed;
  error ~limits:(J.limits ~bytes:3 ()) s {|"ab"|} [] J.Byte_limit;
  error ~limits:(J.limits ~depth:1 ()) (J.list ~max_items:2 list) "[[1]]" [J.Index 0] J.Depth_limit;
  error ~limits:(J.limits ~nodes:2 ()) list "[1,2]" [J.Index 1] J.Node_limit;
  error ~limits:(J.limits ~width:1 ()) list "[1,2]" [] J.Width_limit;
  error ~limits:(J.limits ~string_bytes:1 ()) s {|"é"|} [] J.String_limit;
  error ~limits:(J.limits ~depth:3 ()) J.boolean (String.make 30000 '[') [J.Index 0;J.Index 0;J.Index 0] J.Depth_limit;
  print_endline "Strict JSON decoding, paths, exact numbers, nested schemas, tags, Unicode and admission limits verified."

let () =
  let member = J.object_ (J.map2 (fun id label -> id,label) (f "id" integer) (f "label" s)) in
  let distinct = J.distinct_list ~min_items:1 ~max_items:3 ~key:fst ~compare:Int64.compare member in
  let request = J.object_ (f "members" distinct) in
  value request {|{"members":[{"id":2,"label":"same"},{"id":1,"label":"same"}]}|}
    [2L,"same";1L,"same"];
  error request {|{"members":[{"id":2,"label":"a"},{"id":2,"label":"b"}]}|}
    [field "members";J.Index 1] J.Invalid_value;
  error request {|{"members":[{"id":2,"label":"a"},{"id":"2","label":"b"}]}|}
    [field "members";J.Index 1;field "id"] J.Wrong_type;
  error request {|{"members":[]}|} [field "members"] J.Invalid_value;
  let compared = J.distinct_list ~max_items:3 ~key:String.lowercase_ascii ~compare:String.compare s in
  error compared {|["RED","blue","red"]|} [J.Index 2] J.Invalid_value;
  value compared {|["red","blue"]|} ["red";"blue"];
  invalid (fun () -> J.distinct_list ~max_items:257 ~key:Fun.id ~compare:Int64.compare integer)

let detailed_error ?limits decoder wire expected_path expected_reason =
  match J.decode_detailed ?limits decoder wire with
  | Ok _ -> failwith "expected a structured validation diagnostic"
  | Error diagnostic ->
      assert (J.Diagnostic.path diagnostic = expected_path);
      assert (J.Diagnostic.reason diagnostic = expected_reason);
      diagnostic

let () =
  let records = J.list ~max_items:3 (J.object_ (f "part/~id" integer)) in
  let payload = J.object_ (J.map2 (fun rows tags -> rows,tags)
    (f "rows" records) (f "tags" (J.dictionary ~max_items:3 integer))) in
  let wrong = detailed_error payload
    {|{"rows":[{"part/~id":1},{"part/~id":"private-value"}],"tags":{}}|}
    [field "rows";J.Index 1;field "part/~id"] J.Wrong_type in
  assert (J.Diagnostic.pointer wrong = "/rows/1/part~1~0id");
  ignore (detailed_error payload {|{"rows":[{"PRIVATE-NAME":36}],"tags":{}}|}
    [field "rows";J.Index 0] J.Unknown_field);
  ignore (detailed_error payload {|{"rows":[{"PRIVATE-NAME":1,"PRIVATE-NAME":2}],"tags":{}}|}
    [field "rows";J.Index 0] J.Duplicate_field);
  ignore (detailed_error payload {|{"rows":[{"part/~id":1,"part/~\u0069d":2}],"tags":{}}|}
    [field "rows";J.Index 0;field "part/~id"] J.Duplicate_field);
  ignore (detailed_error payload {|{"rows":[{}],"tags":{}}|}
    [field "rows";J.Index 0;field "part/~id"] J.Missing);
  ignore (detailed_error payload {|{"rows":[],"tags":{"CONFIDENTIAL-KEY":"confidential value"}}|}
    [field "tags"] J.Wrong_type);
  ignore (detailed_error choice {|{"values":[1,"bad"],"kind":"items"}|}
    [field "values";J.Index 1] J.Wrong_type);
  let branch = detailed_error choice {|{"kind":"empty","values":[1]}|} [] J.Unknown_field in
  assert (J.Diagnostic.pointer branch = "");
  ignore (detailed_error choice {|{"values":[1],"values":[2],"kind":"items"}|} [] J.Duplicate_field);
  ignore (detailed_error choice {|{"kind":"items","k\u0069nd":"items"}|}
    [field "kind"] J.Duplicate_field);
  ignore (detailed_error ~limits:(J.limits ~depth:1 ()) records "[{}]" [J.Index 0] J.Depth_limit);
  ignore (detailed_error ~limits:(J.limits ~nodes:2 ()) records "[{},{}]" [J.Index 1] J.Node_limit);
  ignore (detailed_error ~limits:(J.limits ~width:1 ()) records "[{},{}]" [] J.Width_limit);
  ignore (detailed_error ~limits:(J.limits ~string_bytes:8 ()) records
    {|[{"part/~id":"PRIVATE BODY"}]|} [J.Index 0;field "part/~id"] J.String_limit);
  let calls = ref 0 in
  let mapped = J.object_ (J.map (fun value -> incr calls; value) (f "id" integer)) in
  ignore (detailed_error mapped {|{"id":"bad"}|} [field "id"] J.Wrong_type);
  assert (!calls = 0);
  assert (J.decode_detailed mapped {|{"id":6}|} = Ok 6L && !calls = 1);
  print_endline "Public validation diagnostics retain declared JSON pointers and discard submitted member names."
