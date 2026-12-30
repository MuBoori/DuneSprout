open Framework_core

let expect_error = function Ok _ -> Alcotest.fail "expected rejection" | Error _ -> ()
let get = function Ok x -> x | Error _ -> Alcotest.fail "expected acceptance"

let strings () =
  let decode = Validation.string ~min_length:1 ~max_length:4 in
  Alcotest.(check string) "preserves accepted value" "test" (get (decode "test"));
  List.iter (fun value -> expect_error (decode value)) [""; "12345"];
  Alcotest.check_raises "invalid configuration" (Invalid_argument "invalid string limits")
    (fun () -> ignore (Validation.string ~min_length:5 ~max_length:4 "x"))

let unicode_strings () =
  let decode = Validation.utf8_string ~min_scalars:1 ~max_scalars:2 ~max_bytes:6 () in
  List.iter (fun input -> assert (decode input = Ok input)) ["é"; "é"; "λ😀"];
  List.iter (fun input -> expect_error (decode input)) [""; "abc"; "😀😀"; "\xed\xa0\x80"; "\xc0\xaf"];
  assert (Validation.utf8_string ~max_scalars:0 ~max_bytes:0 () "" = Ok "")

let choices () =
  let module J = Structured_json in
  let values = Validation.choices ["draft", `Draft; "公開", `Published] in
  let form = Validation.required "state" (Validation.choice values) in
  let json = J.object_ (J.required "state" (J.choice values)) in
  let longest = String.make 256 'x' in
  let full = Validation.choices ((longest,0) :: List.init 255 (fun i -> string_of_int i,i)) in
  assert (Validation.choice full longest = Ok 0 && Validation.choice full "254" = Ok 254);
  assert (Validation.choice values "rejected-private-input" = Error "invalid choice");
  assert (Validation.decode form ["state","公開"] = Ok `Published);
  assert (J.decode json {|{"state":"公開"}|} = Ok `Published);
  List.iter (fun value -> expect_error (Validation.decode form ["state",value]))
    ["Draft"; " draft"; ""; String.make 257 'a'];
  assert (J.decode json {|{"state":"DRAFT"}|} = Error {J.path=[J.Field "state"];reason=J.Invalid_value});
  assert (J.decode json {|{"state":1}|} = Error {J.path=[J.Field "state"];reason=J.Wrong_type});
  List.iter (fun entries ->
    Alcotest.check_raises "invalid choices" (Invalid_argument "invalid choice declaration")
      (fun () -> ignore (Validation.choices entries)))
    [[]; ["",0]; ["a",1;"a",2]; [String.make 257 'x',0]; [String.make 1 (Char.chr 255),0];
     List.init 257 (fun n -> string_of_int n,n)]

let form_flags () =
  let module V = Validation in
  let bool = V.required "enabled" V.boolean in
  let decode schema value = V.decode schema ["enabled", value] in
  let accepted = V.accepted "enabled" and declined = V.declined "enabled" in
  assert (decode bool "0" = Ok false && decode bool "1" = Ok true);
  List.iter (fun value -> expect_error (decode bool value))
    ["true"; "false"; "on"; "off"; "yes"; "no"; ""; "01"];
  List.iter (fun value -> assert (decode accepted value = Ok ()); expect_error (decode declined value))
    ["yes"; "on"; "true"; "1"];
  List.iter (fun value -> assert (decode declined value = Ok ()); expect_error (decode accepted value))
    ["no"; "off"; "false"; "0"];
  List.iter (fun schema ->
    expect_error (V.decode schema []);
    expect_error (V.decode schema ["enabled","1"; "enabled","0"]);
    expect_error (V.decode schema ["enabled","on"; "admin","1"]);
    List.iter (fun value -> expect_error (decode schema value)) ["ON"; ""; " 1"; "０"; "0 "])
    [accepted; declined]

let confirmation_fields () =
  let module V = Validation in
  let calls = ref 0 in
  let number raw = incr calls; V.integer ~min:1 ~max:10 raw in
  let schema = V.confirmed "number" number in
  let read value confirmation =
    V.decode schema ["number", value; "number_confirmation", confirmation] in
  assert (read "01" "1" = Error [{V.field="number_confirmation"; message="confirmation mismatch"}]);
  List.iter (fun fields -> expect_error (V.decode schema fields)) [
    []; ["number","1"]; ["number_confirmation","1"];
    ["number","1"; "number_confirmation","1"; "number_confirmation","1"];
    ["number","1"; "number_confirmation","1"; "extra","1"]];
  assert (!calls = 0);
  assert (read "01" "01" = Ok 1);
  assert (read "x" "x" = Error [{V.field="number"; message="expected a decimal integer"}]);
  assert (!calls = 2);
  let custom = V.confirmed ~confirmation:"repeat" "quantity" number in
  assert (V.decode custom ["repeat","3"; "quantity","3"] = Ok 3);
  Alcotest.check_raises "distinct names" (Invalid_argument "duplicate schema field: quantity")
    (fun () -> ignore (V.confirmed ~confirmation:"quantity" "quantity" number))

let integers () =
  let decode = Validation.integer ~min:(-10) ~max:20 in
  List.iter (fun (input, expected) ->
    Alcotest.(check int) input expected (get (decode input))) ["-10", -10; "0", 0; "20", 20];
  List.iter (fun input -> expect_error (decode input))
    [""; "21"; "-11"; "+2"; " 2"; "2 "; "0x10"; "1_0"; "--1"; "99999999999999999999999999"]

type command = { name : string; age : int option }
let schema = Validation.(map2 (fun name age -> { name; age })
    (required "name" (string ~min_length:1 ~max_length:20))
    (optional "age" (integer ~min:0 ~max:130)))

let schema_success () =
  let command = get (Validation.decode schema ["name", "Ada"; "age", "37"]) in
  Alcotest.(check string) "typed name" "Ada" command.name;
  Alcotest.(check (option int)) "typed age" (Some 37) command.age;
  Alcotest.(check (option int)) "optional" None (get (Validation.decode schema ["name", "Ada"])).age

let schema_rejections () =
  List.iter (fun fields -> expect_error (Validation.decode schema fields))
    [[]; ["name", ""]; ["name", "Ada"; "admin", "true"];
     ["name", "Ada"; "name", "Eve"]; ["name", "Ada"; "age", "-1"]];
  let errors = match Validation.decode schema ["name", ""; "age", "500"] with
    | Error errors -> errors | Ok _ -> Alcotest.fail "invalid fields accepted" in
  Alcotest.(check (list string)) "both field errors" ["name"; "age"]
    (List.map (fun (error : Validation.error) -> error.field) errors)

let cross_field () =
  let module V = Validation in
  let checked = V.refine_field ~field:"age" ~message:"age required for this name"
      (fun c -> if c.name = "Ada" && c.age = None then None else Some c.name) schema in
  assert (V.decode checked ["name","Ada"; "age","37"] = Ok "Ada");
  assert (V.decode checked ["name","Ada"] = Error [{V.field="age"; message="age required for this name"}]);
  assert (V.decode checked ["name","Ada"; "age",""] = Error [{V.field="age"; message="expected a decimal integer"}]);
  Alcotest.check_raises "undeclared error field" (Invalid_argument "undeclared validation field")
    (fun () -> ignore (V.refine_field ~field:"extra" ~message:"invalid" Option.some schema))

let schema_declarations () =
  Alcotest.check_raises "duplicate schema fields" (Invalid_argument "duplicate schema field: name")
    (fun () -> ignore (Validation.map2 (fun a b -> a, b)
      (Validation.required "name" (Validation.string ~max_length:10))
      (Validation.required "name" (Validation.string ~max_length:10))))

let urls () =
  let numbered = Safe_url.with_page (get (Safe_url.of_string "/reports")) ~page:2 ~per_page:25 in
  Alcotest.(check string) "numbered URL" "/reports?page=2&per_page=25" (Safe_url.to_string (get numbered));
  List.iter (fun raw -> expect_error (Safe_url.with_page (get (Safe_url.of_string raw)) ~page:1 ~per_page:5))
    ["/reports?foo=1"; "/reports#suffix"; "/reports/../other"; "/reports%3Ffilter"; "/r//nested"];
  expect_error (Safe_url.with_page (get (Safe_url.of_string "/")) ~page:0 ~per_page:2);
  List.iter (fun input -> Alcotest.(check string) input input
    (Safe_url.to_string (get (Safe_url.of_string input)))) ["/"; "/users/42"; "/search?q=a%20b&x=1#results"];
  List.iter (fun input -> expect_error (Safe_url.of_string input))
    [""; "javascript:alert(1)"; "https://evil.test"; "//evil.test";
     "/\\evil.test"; "/%2Fevil.test"; "/%5cevil.test"; "/%252fevil.test";
     "/a\nheader"; "/a%0dheader"; "/a%00"; "/a%"; "/a%GG"; "/a b"]

let () = Alcotest.run "core" [
  "validation", [Alcotest.test_case "string limits" `Quick strings;
                 Alcotest.test_case "bounded Unicode scalars" `Quick unicode_strings;
                 Alcotest.test_case "typed string choices" `Quick choices;
                 Alcotest.test_case "form flags and required acknowledgements" `Quick form_flags;
                 Alcotest.test_case "matching form confirmations" `Quick confirmation_fields;
                 Alcotest.test_case "strict integers" `Quick integers;
                 Alcotest.test_case "typed command" `Quick schema_success;
                 Alcotest.test_case "cross-field validation" `Quick cross_field;
                 Alcotest.test_case "reject invalid fields" `Quick schema_rejections;
                 Alcotest.test_case "reject duplicate declarations" `Quick schema_declarations];
  "local URLs", [Alcotest.test_case "origin and encoding restrictions" `Quick urls]
]
