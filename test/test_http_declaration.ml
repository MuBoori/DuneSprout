module D = Framework_http_internal.Declaration

let url s = Result.get_ok (Framework_core.Safe_url.of_string s)
let public ?(name = "home") ?(path = "/") ?(reason = "Framework demonstration") () =
  D.public_get ~name ~path:(url path) ~reason

let invalid label = function
  | Error D.Invalid_declaration -> ()
  | _ -> Alcotest.fail label

let identifiers () =
  let private_route policy = D.protected_read ~meth:D.Head ~name:"private" ~path:(url "/p") ~policy in
  List.iter (fun name ->
    invalid "invalid route name" (public ~name ());
    invalid "invalid policy name" (private_route name))
    [""; "1a"; "A"; "a?"; "a/b"; "a\n"; "é"; String.make 65 'a'];
  List.iter (fun name ->
    let row = D.entry (Result.get_ok (public ~name ())) in
    Alcotest.(check string) "validated name" name row.name;
    let private_row = D.entry (Result.get_ok (private_route name)) in
    Alcotest.(check bool) "protected HEAD" true
      (private_row.meth = D.Head && private_row.access = D.Protected name))
    ["a"; "a0_.-"; String.make 64 'z']

let paths () =
  List.iter (fun path -> invalid "invalid route path" (public ~path ()))
    ["/a//b"; "/a/"; "/."; "/x/.."; "/./y"; "/?query"; "/#fragment";
     "/%61"; "/é"; "/a:b"; "/" ^ String.make 256 'a'];
  List.iter (fun path ->
    let row = D.entry (Result.get_ok (public ~path ())) in
    Alcotest.(check bool) "public GET metadata" true
      (row.path = path && row.meth = D.Get && row.access = D.Public "Framework demonstration"))
    ["/"; "/a/Z0._-~"; "/..."; "/" ^ String.make 255 'a']

let reasons () =
  List.iter (fun reason -> invalid "invalid reason" (public ~reason ()))
    [""; String.make 128 ' '; "a\000b"; "a\tb"; "a\127"; "é"; String.make 129 'r'];
  List.iter (fun reason ->
    let row = D.entry (Result.get_ok (public ~reason ())) in
    Alcotest.(check bool) "verbatim reason" true (row.access = D.Public reason))
    ["!"; " hello ~ "; String.make 127 ' ' ^ "!"]

let numeric () =
  let module H = Framework_http.Http in
  let endpoint = Result.get_ok (H.public_numeric_get ~name:"item" ~prefix:(url "/items")
      ~parameter:"id" ~reason:"Public item") in
  let id = Option.get (H.Numeric_id.of_int64 Int64.max_int) in
  let rendered = Framework_core.Safe_url.to_string (H.numeric_link endpoint id) in
  Alcotest.(check string) "maximum ID round trips" "/items/9223372036854775807" rendered;
  Alcotest.(check bool) "zero cannot be constructed" true (H.Numeric_id.of_int64 0L = None);
  let route = H.route_numeric endpoint (fun () _ -> H.text "item") in
  let registry = Result.get_ok (H.create [route]) in
  let linked = Option.map Framework_core.Safe_url.to_string (H.url_for_numeric_get registry ~name:"item" id) in
  Alcotest.(check (option string)) "named numeric link" (Some rendered) linked;
  Alcotest.(check bool) "a numeric template has no zero-argument URL" true (H.url_for_get registry ~name:"item" = None);
  List.iter (fun parameter ->
    match H.public_numeric_get ~name:"invalid" ~prefix:(url "/items") ~parameter ~reason:"Public item" with
    | Error H.Invalid_declaration -> ()
    | _ -> Alcotest.fail "expected invalid numeric parameter declaration")
    [""; "1d"; "item.id"; "Id"; "item/id"; String.make 33 'i'];
  let duplicate = Result.get_ok (H.public_numeric_get ~name:"item.second" ~prefix:(url "/items")
      ~parameter:"other" ~reason:"Public alternative") in
  (match H.create [route; H.route_numeric duplicate (fun () _ -> H.text "second")] with
   | Error H.Duplicate_declaration -> ()
   | _ -> Alcotest.fail "expected duplicate numeric prefix rejection");
  let overlap = Result.get_ok (H.public_get ~name:"collision" ~path:(url "/items/1")
      ~reason:"Collision") |> fun e -> H.route e (fun () () -> H.text "collision") in
  List.iter (fun routes ->
    match H.create routes with
    | Error H.Duplicate_declaration -> ()
    | _ -> Alcotest.fail "expected numeric/exact overlap rejection")
    [[route;overlap];[overlap;route]]

let slug () =
  let module H = Framework_http.Http in
  let module G = H.Route_group in
  let group = Result.get_ok (G.make ~name:"workspace" ~prefix:(url "/work") ()) in
  let nested = Result.get_ok (G.make ~parent:group ~name:"stories" ~prefix:(url "/stories") ()) in
  let endpoint = Result.get_ok (G.public_slug_get nested ~name:"show" ~prefix:(url "/")
      ~parameter:"story" ~reason:"Public story") in
  let read = H.route_slug endpoint (fun () slug -> H.text (H.Slug.to_string slug)) in
  let value = Option.get (H.Slug.of_string "a-42-b") in
  List.iter (fun s -> Alcotest.(check bool) "noncanonical slug" true (H.Slug.of_string s = None))
    ["";"-a";"a-";"a--b";"A";"a_b";"%61";"a/b";"a?b";"a#b";"a\n";"é";String.make 65 'a'];
  List.iter (fun s -> Alcotest.(check bool) "canonical slug" true (Option.is_some (H.Slug.of_string s)))
    ["a";"42";"00";"a-b-c";String.make 64 'a'];
  let static ?(head=false) name path =
    if head then
      let module C = Framework_http_internal.Contract in
      let declared = Result.get_ok (D.public_head ~name ~path:(url path) ~reason:"Static sibling") in
      C.route (C.bind declared ~prepare:(fun _ _ -> Ok ((), ()))) (fun () () -> H.text "")
    else H.route (Result.get_ok (H.public_get ~name ~path:(url path) ~reason:"Static sibling"))
      (fun () () -> H.text "") in
  let numeric = H.route_numeric (Result.get_ok (H.public_numeric_get ~name:"number"
      ~prefix:(url "/work/stories") ~parameter:"id" ~reason:"Public numeric story"))
      (fun () _ -> H.text "") in
  let duplicate routes = match H.create routes with
    | Error H.Duplicate_declaration -> ()
    | _ -> Alcotest.fail "overlapping slug route was accepted" in
  let exact = static "canonical" "/work/stories/a-42-b" in
  let exact_head = static ~head:true "canonical.head" "/work/stories/0" in
  List.iter (fun collision -> duplicate [read;collision]; duplicate [collision;read])
    [exact;exact_head;numeric];
  let registry = Result.get_ok (H.create [read;static "case" "/work/stories/A";
      static "underscore" "/work/stories/a_b"; static "nested" "/work/stories/news/archive"]) in
  let name = "workspace.stories.show" in
  Alcotest.(check string) "declared slug link" "/work/stories/a-42-b"
    (Framework_core.Safe_url.to_string (H.slug_link endpoint value));
  Alcotest.(check (option string)) "registered slug link" (Some "/work/stories/a-42-b")
    (Option.map Framework_core.Safe_url.to_string (H.url_for_slug_get registry ~name value));
  Alcotest.(check bool) "no unparameterized or numeric reverse link" true
    (H.url_for_get registry ~name = None &&
     H.url_for_numeric_get registry ~name (Option.get (H.Numeric_id.of_int64 1L)) = None);
  let boundary_prefix = "/" ^ String.make 190 'a' in
  let boundary = Result.get_ok (H.public_slug_get ~name:"boundary" ~prefix:(url boundary_prefix)
      ~parameter:"slug" ~reason:"Story") in
  Alcotest.(check int) "maximum rendered path" 256
    (String.length (Framework_core.Safe_url.to_string (H.slug_link boundary
      (Option.get (H.Slug.of_string (String.make 64 'b'))))));
  let long_prefix = "/" ^ String.make 191 'a' in
  match H.public_slug_get ~name:"overlong" ~prefix:(url long_prefix) ~parameter:"slug" ~reason:"Story" with
  | Error H.Invalid_declaration -> ()
  | _ -> Alcotest.fail "accepted a prefix that cannot fit the maximum slug"

let groups () =
  let module H = Framework_http.Http in
  let module G = H.Route_group in
  let group = Result.get_ok (G.make ~name:"workspace" ~prefix:(url "/work") ()) in
  let nested = Result.get_ok (G.make ~parent:group ~name:"reports" ~prefix:(url "/reports") ()) in
  let expect_invalid = function
    | Error H.Invalid_declaration -> ()
    | _ -> Alcotest.fail "expected invalid group or child declaration" in
  List.iter (fun name -> expect_invalid (G.make ~name ~prefix:(url "/work") ()))
    [""; "Work"; ".work"; "work."; "work..more"; "work.1"; String.make 65 'x'];
  List.iter (fun path -> expect_invalid (G.make ~name:"work" ~prefix:(url path) ()))
    ["/"; "/a/"; "/a//b"; "/a/.."; "/a?x=1"; "/a#frag"; "/%61"];
  expect_invalid (G.target nested ~name:"invalid" ~path:(url "/a/../b"));
  expect_invalid (G.target nested ~name:"bad." ~path:(url "/"));
  let long = Result.get_ok (G.make ~name:(String.make 63 'a') ~prefix:(url "/limit") ()) in
  expect_invalid (G.target long ~name:"x" ~path:(url "/"));
  expect_invalid (G.make ~parent:long ~name:"x" ~prefix:(url "/x") ());
  let long = Result.get_ok (G.make ~name:"limit" ~prefix:(url ("/" ^ String.make 253 'x')) ()) in
  expect_invalid (G.target long ~name:"x" ~path:(url "/aa"));
  expect_invalid (G.make ~parent:long ~name:"x" ~prefix:(url "/aa") ());
  expect_invalid (G.public_get nested ~name:"bad" ~path:(url "/") ~reason:"");
  let home = Result.get_ok (G.public_get nested ~name:"index" ~path:(url "/") ~reason:"Reports index") in
  let item = Result.get_ok (G.public_numeric_get nested ~name:"show" ~prefix:(url "/items")
    ~parameter:"id" ~reason:"Approved item") in
  let paged = Result.get_ok (G.public_paged_get nested ~name:"pages" ~path:(url "/pages")
    ~reason:"Approved pages" ~default_per_page:10) in
  let cursor = Result.get_ok (G.public_cursor_get nested ~name:"history" ~path:(url "/history")
    ~reason:"Approved history") in
  let resource = Result.get_ok (Framework_core.Json_api.resource ~type_:"reports" ~id:Fun.id []) in
  let json = Result.get_ok (G.public_json_api_get nested ~name:"json" ~path:(url "/json")
    ~reason:"Approved JSON reports" ~resource) in
  let cursor_token = Result.get_ok (Framework_core.Cursor_token.of_string "AAAA") in
  Alcotest.(check string) "grouped cursor link" "/work/reports/history?cursor=AAAA"
    (Framework_core.Safe_url.to_string (H.cursor_link cursor cursor_token));
  let home = H.route home (fun () () -> H.text "home")
  and item_route = H.route_numeric item (fun () _ -> H.text "item")
  and pages = H.route paged (fun () _ -> H.text "pages") in
  let registry = Result.get_ok (H.create [home;item_route;pages;
    H.route cursor (fun () _ -> H.text "cursor"); H.route json (fun () _ -> H.text "JSON")]) in
  let id = Option.get (H.Numeric_id.of_int64 2L) in
  Alcotest.(check (option string)) "named nested root"
    (Some "/work/reports") (Option.map Framework_core.Safe_url.to_string
      (H.url_for_get registry ~name:"workspace.reports.index"));
  Alcotest.(check string) "nested numeric reverse link" "/work/reports/items/2"
    (Framework_core.Safe_url.to_string (H.numeric_link item id));
  Alcotest.(check (option string)) "registered nested numeric link" (Some "/work/reports/items/2")
    (Option.map Framework_core.Safe_url.to_string
      (H.url_for_numeric_get registry ~name:"workspace.reports.show" id));
  Alcotest.(check string) "grouped query link" "/work/reports/pages?page=2&per_page=10"
    (Framework_core.Safe_url.to_string (Result.get_ok (H.page_link paged ~page:2 ~per_page:10)));
  let manifest = H.routes registry in
  Alcotest.(check bool) "grouped JSON:API query is retained" true
    (List.exists (fun (row : H.manifest_entry) ->
      row.name = "workspace.reports.json" && Option.is_some row.json_api_query) manifest);
  Alcotest.(check bool) "grouped cursor query is retained" true
    (List.exists (fun (row : H.manifest_entry) ->
      row.name = "workspace.reports.history" && row.cursor_query) manifest);
  Alcotest.(check bool) "effective names and access overlays" true
    (List.exists (fun (row : H.manifest_entry) ->
      row.name = "workspace.reports.show" && row.path = "/work/reports/items/{id}" &&
      row.access = H.Public "Approved item" && row.csrf = H.Safe_method && row.path_parameter = Some "id")
      manifest);
  let exact name path = H.route (Result.get_ok (H.public_get ~name ~path:(url path) ~reason:"Fixture"))
    (fun () () -> H.text "conflict") in
  let no_collision = function
    | Error H.Duplicate_declaration -> ()
    | _ -> Alcotest.fail "expected collision in the effective registry" in
  no_collision (H.create [home;exact "workspace.reports.index" "/disjoint"]);
  no_collision (H.create [home;exact "unrelated" "/work/reports"]);
  let number = exact "number" "/work/reports/items/2" in
  no_collision (H.create [item_route;number]);
  no_collision (H.create [number;item_route])

let reserved_signed_policy () =
  let module H = Framework_http.Http in
  let module C = Framework_http_internal.Contract in
  let declaration = Result.get_ok (D.protected_read ~meth:Get ~name:"masquerade"
    ~path:(url "/masquerade") ~policy:"signed_url") in
  let endpoint = C.bind declaration ~prepare:(fun _ _ -> Ok ((), ())) in
  match H.create [H.route endpoint (fun () () -> H.text "unguarded")] with
  | Error H.Invalid_declaration -> ()
  | _ -> Alcotest.fail "ordinary route must not advertise the signed policy"

let reserved_signed_once_policy () =
  let module H = Framework_http.Http in
  let module C = Framework_http_internal.Contract in
  let declaration = Result.get_ok (D.protected_read ~meth:Get ~name:"masquerade.once"
    ~path:(url "/masquerade-once") ~policy:"signed_url_once") in
  let endpoint = C.bind declaration ~prepare:(fun _ _ -> Ok ((), ())) in
  (match H.create [H.route endpoint (fun () () -> H.text "unguarded")] with
   | Error H.Invalid_declaration -> ()
   | _ -> Alcotest.fail "ordinary route must not advertise the single-use signed policy");
  let signed = C.bind_signed declaration ~prepare:(fun _ _ -> Error C.Forbidden) in
  match H.create [H.route signed (fun () () -> H.text "screened")] with
  | Ok _ -> ()
  | Error _ -> Alcotest.fail "single-use signed policy must accept the signed binding"

let () = Alcotest.run "http declaration" ["metadata", List.map
  (fun (name, test) -> Alcotest.test_case name `Quick test)
  ["identifiers", identifiers; "paths", paths; "reasons", reasons; "numeric", numeric; "slug", slug; "nested route groups", groups; "reserved signed policy", reserved_signed_policy;
   "reserved single-use signed policy", reserved_signed_once_policy]]
