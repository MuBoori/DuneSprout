open Framework_view

let contains haystack needle =
  let rec scan index =
    index + String.length needle <= String.length haystack &&
    (String.sub haystack index (String.length needle) = needle || scan (index + 1)) in
  scan 0

let markup () =
  let html = View.(render (page ~title:"<script>alert(1)</script>"
    [h1 [text "Hello <img src=x onerror=alert(1)>"]; p [text "A & B"]])) in
  Alcotest.(check bool) "title escaped" true (contains html "&lt;script&gt;");
  Alcotest.(check bool) "element escaped" true (contains html "&lt;img");
  Alcotest.(check bool) "ampersand escaped" true (contains html "A &amp; B");
  Alcotest.(check bool) "no executable script" false (contains html "<script>");
  Alcotest.(check bool) "document" true (contains html "<!DOCTYPE html>")

let links () =
  let url = match Framework_core.Safe_url.of_string "/search?q=one&x=two" with
    | Ok url -> url | Error _ -> Alcotest.fail "valid URL rejected" in
  let html = View.(render (page ~title:"Link" [p [a url ~label:"<click>"]])) in
  Alcotest.(check bool) "attribute escaped" true (contains html "href=\"/search?q=one&amp;x=two\"");
  Alcotest.(check bool) "label escaped" true (contains html "&lt;click&gt;")

let layouts () =
  let row label = View.[p [text label]] in
  let html = View.(render (layout ~title:"A & B" ~header:[h1 [text "Directory"]]
    ~footer:[p [text "End"]] [unordered_list ~item:row ["First"; "<second>"]])) in
  List.iter (fun fragment -> Alcotest.(check bool) fragment true (contains html fragment))
    ["<header><h1>Directory</h1></header><main>"; "<ul><li><p>First</p></li><li><p>&lt;second&gt;</p></li></ul>";
     "</main><footer><p>End</p></footer>"; "<title>A &amp; B</title>"];
  let minimal = View.(render (layout ~title:"Empty" [])) in
  Alcotest.(check bool) "absent optional regions" true (contains minimal "<body><main></main></body>")

let form_fields () =
  let module F = View.Form in
  let valid label result = Alcotest.(check bool) label true (Option.is_some result) in
  let invalid label result = Alcotest.(check bool) label true (Option.is_none result) in
  let field = Option.get (F.text ~name:"headline" ~label:"Headline" ()) in
  let box name = F.checkbox ~name ~label:"Select" () in
  let make checkboxes fields = F.make_with_checkboxes ~submit:"Save" ~checkboxes fields in
  invalid "reserved checkbox name" (box "_token");
  invalid "duplicate checkbox" (make [Option.get (box "terms"); Option.get (box "terms")] []);
  invalid "cross-control name collision" (make [Option.get (box "headline")] [field]);
  let boxes = List.init 16 (fun i -> Option.get (box (String.make 1 (Char.chr (97 + i))))) in
  valid "sixteen checkboxes" (make boxes []);
  invalid "combined form control bound" (make boxes [field]);
  let error = Option.get (F.checkbox ~name:"terms" ~label:"Select" ~error:"Required" ()) in
  assert (F.has_errors (Option.get (make [error] [])));
  valid "typed form" (F.make ~submit:"Save" [field]);
  invalid "duplicate field" (F.make ~submit:"Save" [field;field]);
  List.iter (fun name -> invalid "invalid field name" (F.hidden ~name ~value:"x"))
    ["_token"; ""; "has space"; "Bad"; "a\""; String.make 33 'a'];
  invalid "disallowed text control" (F.text ~name:"headline" ~label:"Label" ~value:"a\nb" ());
  invalid "invalid UTF-8 in error" (F.text ~name:"headline" ~label:"Label" ~error:"\xff" ());
  invalid "overlong hidden value" (F.hidden ~name:"id" ~value:(String.make 65 'a'));
  valid "multiline text" (F.textarea ~name:"body" ~label:"Body" ~value:"a\nb" ())

module Rich = View.Rich_text.V1

let rich_text () =
  let rich = Result.get_ok (Rich.sanitize
    {|A &amp; B <strong><em>C</em></strong><br><code>&lt;img&gt;</code><a href="/docs"><strong>Guide</strong></a>|}) in
  let doc = View.(layout ~title:"Rich" [unordered_list ~item:(fun x -> [p [Rich.inline x]]) [rich]]) in
  let html = View.render doc in
  List.iter (fun value -> Alcotest.(check bool) value true (contains html value))
    ["A &amp; B"; "<strong><em>C</em></strong>"; "<br";
     "<code>&lt;img&gt;</code>"; "<a href=\"/docs\">"; "<strong>Guide</strong>"];
  Alcotest.(check bool) "no image element" false (contains html "<img");
  Alcotest.(check bool) "nested content carries limit" true (View.contains_rich_text doc);
  Alcotest.(check bool) "ordinary content keeps its policy" false
    (View.contains_rich_text View.(page ~title:"Plain" [p [text "Hi"]]));
  Alcotest.(check (option string)) "exact bounded document" (Some html)
    (View.render_bounded ~max_bytes:(String.length html) doc);
  Alcotest.(check (option string)) "one byte too many" None
    (View.render_bounded ~max_bytes:(String.length html - 1) doc)

let rich_input_guards () =
  let valid input = Alcotest.(check bool) "accepted fragment" true (Result.is_ok (Rich.sanitize input)) in
  let invalid input = Alcotest.(check bool) "rejected fragment" true (Result.is_error (Rich.sanitize input)) in
  List.iter invalid [
    "<script>alert(1)</script>"; "<svg><a href=\"/safe\">value</a></svg>";
    "<strong onclick=\"alert(1)\">wrong</strong>"; "<em class=\"name\">styled</em>";
    "<a href=\"/safe\" href=\"/other\">duplicate</a>"; "<a title=\"other\" href=\"/safe\">unexpected</a>";
    "<a href=\"javascript:alert(1)\">bad</a>"; "<a href=\"//remote.test\">bad</a>";
    "<a href=\"https://remote.test\">bad</a>"; "<a href=\"/%2e%2e/private\">bad</a>";
    "<a href=\"/x?y=1\">bad</a>"; "<a href=\"/a/../b\">bad</a>";
    "<a href=\"/\\remote.test\">bad</a>"; "<a href=\"/&#47;remote.test\">bad</a>";
    "<a href=\"/a\"><em><a href=\"/b\">nested</a></em></a>";
    "<strong><em>broken</strong></em>"; "<Em>wrong case</Em>"; "<em/>"; "</code>";
    "<!--comment-->"; "<a href='/safe'>unsupported quote</a>"; "&unknown;"; "&#60;";
    "ok\x00bad"; "\xc0\xaf"; "<strong>partial" ];
  valid (String.make 4096 'x');
  invalid (String.make 4097 'x');
  let repeat count text = String.concat "" (List.init count (fun _ -> text)) in
  valid (repeat 8 "<em>" ^ repeat 8 "</em>");
  invalid (repeat 9 "<em>" ^ repeat 9 "</em>");
  valid (repeat 128 "<br>");
  invalid (repeat 129 "<br>")

let () = Alcotest.run "view" ["rendering", [
  Alcotest.test_case "hostile text is inert" `Quick markup;
  Alcotest.test_case "compiled layout and list slots" `Quick layouts;
  Alcotest.test_case "safe links" `Quick links;
  Alcotest.test_case "validated form declaration" `Quick form_fields;
  Alcotest.test_case "rich text composes and remains escaped" `Quick rich_text;
  Alcotest.test_case "rich text rejects malformed input and enforces exact limits" `Quick rich_input_guards
]]
