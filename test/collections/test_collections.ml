module C = Framework_core.Collection

let eager () =
  let values = [2; 1; 2; 3] in
  Alcotest.(check (list string)) "map preserves order and duplicates"
    ["2";"1";"2";"3"] (C.map string_of_int values);
  Alcotest.(check (list int)) "filter preserves order" [2;1;2] (C.filter (fun n -> n < 3) values);
  Alcotest.(check string) "reduce visits left to right" "2123"
    (C.reduce ~init:"" (fun acc n -> acc ^ string_of_int n) values);
  Alcotest.(check int) "empty reduce" 7 (C.reduce ~init:7 (+) []);
  Alcotest.(check (list int)) "empty map" [] (C.map succ []);
  Alcotest.(check (list int)) "empty filter" [] (C.filter (fun _ -> true) [])

let grouping () =
  let values = ["Zulu"; "alpha"; "ZULU"; "beta"; "ALPHA"; "alpha"] in
  let calls = ref 0 in
  let compare a b = String.compare (String.lowercase_ascii a) (String.lowercase_ascii b) in
  let grouped = C.group_by ~compare ~key:(fun value -> incr calls; value) values in
  Alcotest.(check (list (pair string (list string)))) "representative and group order"
    ["Zulu",["Zulu";"ZULU"]; "alpha",["alpha";"ALPHA";"alpha"]; "beta",["beta"]] grouped;
  Alcotest.(check int) "key once per item" 6 !calls;
  Alcotest.(check (list (pair int (list int)))) "empty input" []
    (C.group_by ~compare:Int.compare ~key:Fun.id [])

let chunks () =
  let calls = ref 0 in
  let rec source n () = incr calls; Seq.Cons (n,source (n+1)) in
  let source = Seq.once (source 0) in
  List.iter (fun size ->
    Alcotest.(check bool) "invalid size" true (Option.is_none (C.chunk ~size source))) [0;-1;min_int];
  let chunks = Option.get (C.chunk ~size:3 source) in
  Alcotest.(check int) "construction is lazy" 0 !calls;
  let page,rest = Option.get (Seq.uncons chunks) in
  Alcotest.(check (list int)) "first chunk" [0;1;2] page;
  Alcotest.(check int) "no lookahead" 3 !calls;
  Alcotest.(check (list int)) "second chunk" [3;4;5] (fst (Option.get (Seq.uncons rest)));
  Alcotest.(check int) "bounded consumption" 6 !calls;
  let finite size values = List.of_seq (Option.get (C.chunk ~size (Seq.once (List.to_seq values)))) in
  List.iter (fun (size,values,expected) ->
    Alcotest.(check (list (list int))) "finite input" expected (finite size values))
    [1,[],[]; 1,[4;4],[[4];[4]]; 2,[1;2;3;4],[[1;2];[3;4]];
     2,[1;2;3],[[1;2];[3]]; max_int,[1;2],[[1;2]]]

let () = Alcotest.run "collections" ["typed collections", [
  Alcotest.test_case "mapping, filtering and reduction" `Quick eager;
  Alcotest.test_case "stable grouping" `Quick grouping;
  Alcotest.test_case "lazy single-pass chunks" `Quick chunks;
]]
