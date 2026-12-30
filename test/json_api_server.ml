module J = Framework_core.Json_api
module H = Framework_http.Http
let ok = Result.get_ok
let local url = ok (Framework_core.Safe_url.of_string url)
type article = { id : string; title : string; private_email : string; reviewer : J.linkage }
let records = [
  {id="1"; title="Snow \"& λ"; private_email="owner@example.test"; reviewer=J.Absent};
  {id="2"; title="Untouched"; private_email="other@example.test"; reviewer=J.Unrequested};
  {id="3"; title="Reviewed"; private_email="reviewer@example.test"; reviewer=J.Present "p1"};
]
(* Compare the exact wire representation and byte budget with the reference
   string encoder for ASCII bytes, escaped characters and multibyte UTF-8. *)
let () =
  let text = ok (J.resource ~type_:"texts" ~id:(fun _ -> "1")
    [J.attribute "value" (fun value -> J.String value)]) in
  let verify value =
    let buffer = Buffer.create 32 in
    let encoder = Jsonm.encoder (`Buffer buffer) in
    ignore (Jsonm.encode encoder (`Lexeme (`String value)));
    ignore (Jsonm.encode encoder `End);
    let expected = {|{"data":{"type":"texts","id":"1","attributes":{"value":|} ^
      Buffer.contents buffer ^ "}}}" in
    let length = String.length expected in
    assert (J.body (ok (J.one ~max_bytes:length text value)) = expected);
    assert (J.one ~max_bytes:(length-1) text value = Error J.Output_limit) in
  for i = 0 to 127 do verify (String.make 1 (Char.chr i)) done;
  List.iter verify [""; "A small / test"; "é雪"; "𝄞"]

type person = { public_id : string; name : string; hidden : string }
let person = ok (J.resource ~type_:"people" ~id:(fun person -> person.public_id)
  [J.attribute "name" (fun person -> assert (person.hidden <> ""); J.String person.name)])
let title_probes = ref 0
let link_probes = ref 0
let reviewer_self row =
  assert (row.reviewer <> J.Unrequested);
  Some (local ("/articles/" ^ row.id ^ "/relationships/reviewer"))

let resource = ok (J.resource ~type_:"articles" ~id:(fun row -> row.id) [
  J.attribute "title" (fun row -> incr title_probes; J.String row.title);
  J.include_to_one "reviewer" person ~self:reviewer_self ~related:(fun _ -> incr link_probes; Some (local "/people"))
    (fun row -> match row.reviewer with
      | J.Unrequested -> J.Not_loaded
      | J.Absent -> J.Loaded_none
      | J.Present public_id -> J.Loaded {public_id; name="Public Reviewer"; hidden="secret@example.test"})
])
type collection_record = {
  key : string;
  contributors : person J.to_many;
  topics : string J.to_many;
}
let author public_id name = {public_id;name;hidden="hidden@example.test"}
let many_projected = ref 0
let many_linked = ref 0
let collection_resource = ok (J.resource ~type_:"collections" ~id:(fun row -> row.key) [
  J.include_to_many "contributors" person
    ~self:(fun _ -> incr many_linked; Some (local "/collection-relationships/contributors"))
    ~related:(fun _ -> Some (local "/people"))
    (fun row -> incr many_projected; row.contributors);
  J.relationship_to_many "topics" ~type_:"topics" (fun row -> row.topics);
])
let author_one = author "p1" "First contributor"
let author_two = author "p2" "Second contributor"
let collections = [
  {key="one";contributors=J.Many [];topics=J.Many_unrequested};
  {key="two";contributors=J.Many_unrequested;topics=J.Many_unrequested};
  {key="three";contributors=J.Many [author_two;author_one];topics=J.Many ["z";"a"]};
  {key="four";contributors=J.Many [author_one];topics=J.Many []};
]

let nested_leaf = ok (J.resource ~type_:"badges" ~id:Fun.id [
  J.attribute "caption" (fun value -> J.String value)
])
let nested_badge_probes = ref 0
let nested_person = ok (J.resource ~type_:"authors" ~id:(fun person -> person.public_id) [
  J.attribute "name" (fun person -> J.String person.name);
  J.include_to_one "badge" nested_leaf (fun _ -> incr nested_badge_probes; J.Loaded "shared")
])
let nested_team = ok (J.resource ~type_:"teams" ~id:fst [
  J.include_to_many "writers" nested_person (fun (_, people) -> J.Many people)
])
let nested = ok (J.resource ~type_:"publications" ~id:(fun _ -> "pub")
  ~nested_includes:["team.writers"; "team.writers.badge"; "editor.badge"] [
  J.include_to_one "team" nested_team (fun _ -> J.Loaded ("team", [author_one; author_two]));
  J.include_to_one "editor" nested_person (fun _ -> J.Loaded author_one)
])
let nested_route =
  let endpoint = ok (H.public_json_api_get ~name:"nested-query" ~path:(local "/nested-query")
    ~reason:"Synthetic nested compound query fixture" ~resource:nested) in
  H.route endpoint (fun () selection ->
    let before = !nested_badge_probes in
    let document = ok (J.query_one selection ()) in
    if J.query_include_names selection = ["team.writers.badge"; "editor"; "team"] then
      assert (!nested_badge_probes = before + 2);
    H.json_api document)

let api =
  let route name url render =
    let endpoint = ok (H.public_get ~name ~path:(local url) ~reason:"Synthetic resource fixture") in
    H.route endpoint (fun () () -> render ()) in
  let sparse = ok (J.fieldset resource ["reviewer"]) in
  let no_fields = ok (J.fieldset resource []) in
  let include_reviewer = ok (J.includes resource ["reviewer"]) in
  let next = ok (Framework_core.Safe_url.with_page (local "/articles") ~page:2 ~per_page:3) in
  let one () = H.json_api (ok (J.one resource (List.hd records))) in
  let identifiers () =
    let projected = ok (J.resource ~type_:"articles" ~id:(fun row -> row.id)
      [J.relationship "reviewer" ~type_:"people" ~self:reviewer_self (fun row -> row.reviewer)]) in
    H.json_api (ok (J.collection projected records)) in
  let page () =
    let before = !link_probes in
    let document = ok (J.collection ~links:(J.links ~next ()) resource records) in
    assert (!link_probes = before + 2);
    H.json_api document in
  let selected () =
    let before = !title_probes in
    let document = ok (J.collection ~fields:sparse resource records) in
    assert (!title_probes = before);
    H.json_api document in
  let empty () = H.json_api (ok (J.collection resource [])) in
  let minimal () =
    let before = !title_probes, !link_probes in
    let document = ok (J.one ~fields:no_fields resource (List.hd records)) in
    assert ((!title_probes, !link_probes) = before);
    H.json_api document in
  let compound () =
    let repeated = { (List.nth records 2) with id="4" } in
    H.json_api (ok (J.collection ~include_:include_reviewer resource (records @ [repeated]))) in
  let rejected () =
    assert (String.ends_with ~suffix:"@example.test" (List.hd records).private_email);
    assert (J.fieldset resource ["private_email"] = Error J.Invalid_fieldset);
    assert (J.fieldset resource ["title";"title"] = Error J.Invalid_fieldset);
    assert (J.includes resource ["title"] = Error J.Invalid_fieldset);
    assert (J.includes resource ["reviewer.reviewer"] = Error J.Invalid_fieldset);
    assert (J.one ~include_:include_reviewer ~fields:no_fields resource (List.hd records) = Error J.Invalid_fieldset);
    let fake_badge = ok (J.resource ~type_:"badges" ~id:Fun.id []) in
    let branches = [
      J.include_to_one "author" nested_person (fun _ -> failwith "declaration projection ran");
      J.include_to_one "badge" fake_badge (fun _ -> failwith "declaration projection ran");
    ] in
    assert (J.resource ~type_:"branches" ~id:Fun.id ~nested_includes:["author.badge"] branches =
      Error J.Invalid_declaration);
    assert (J.resource ~type_:"branches" ~id:Fun.id ~nested_includes:["author.name"] branches =
      Error J.Invalid_declaration);
    assert (J.resource ~type_:"branches" ~id:Fun.id ~nested_includes:["author.badge.x.y"] branches =
      Error J.Invalid_declaration);
    let direct = List.init 32 (fun index ->
      J.include_to_one ("edge" ^ string_of_int index) nested_person (fun _ -> J.Not_loaded)) in
    assert (Result.is_ok (J.resource ~type_:"branches" ~id:Fun.id direct));
    assert (J.resource ~type_:"branches" ~id:Fun.id ~nested_includes:["edge0.badge"] direct =
      Error J.Invalid_declaration);
    let other_people = ok (J.resource ~type_:"people" ~id:(fun name -> name) []) in
    assert (J.resource ~type_:"articles" ~id:(fun row -> row.id) [
      J.include_to_one "reviewer" person (fun _ -> J.Not_loaded);
      J.include_to_one "author" other_people (fun _ -> J.Not_loaded);
    ] = Error J.Invalid_declaration);
    let other = ok (J.resource ~type_:"articles" ~id:(fun row -> row.id)
      [J.attribute "title" (fun _ -> failwith "foreign fieldset callback ran")]) in
    assert (J.one ~fields:sparse other (List.hd records) = Error J.Invalid_fieldset);
    assert (J.one resource { (List.hd records) with title="\255" } = Error J.Invalid_value);
    assert (J.collection resource [List.hd records; List.hd records] = Error J.Invalid_value);
    let row = List.hd collections in
    let same_type = ok (J.resource ~type_:"collections" ~id:Fun.id []) in
    assert (J.resource ~type_:"collections" ~id:(fun row -> row.key) [
      J.include_to_many "recursive" same_type (fun _ -> J.Many_unrequested);
    ] = Error J.Invalid_declaration);
    assert (J.resource ~type_:"collections" ~id:(fun row -> row.key) [
      J.include_to_one "reviewer" person (fun _ -> J.Not_loaded);
      J.include_to_many "authors" other_people (fun _ -> J.Many_unrequested);
    ] = Error J.Invalid_declaration);
    assert (J.one collection_resource {row with contributors=J.Many [author_one;author_one]} = Error J.Invalid_value);
    assert (J.one collection_resource {row with topics=J.Many ["x";"x"]} = Error J.Invalid_value);
    assert (J.one collection_resource {row with topics=J.Many [""]} = Error J.Invalid_value);
    let fields = ok (J.fieldset collection_resource ["topics"]) in
    let before = !many_projected,!many_linked in
    ignore (ok (J.one ~fields collection_resource {row with contributors=J.Many [author_one;author_one]}));
    assert ((!many_projected,!many_linked) = before);
    List.iter (fun url -> assert (Result.is_error (Framework_core.Safe_url.of_string url)))
      ["//outside.example"; "/%2foutside.example"; "https://outside.example"];
    H.text "rejected" in
  let bounded () =
    let body = J.body (ok (J.one resource (List.hd records))) in
    let bytes = String.length body in
    assert (J.body (ok (J.one ~max_bytes:bytes resource (List.hd records))) = body);
    assert (J.one ~max_bytes:(bytes - 1) resource (List.hd records) = Error J.Output_limit);
    assert (J.collection resource (List.init 101 (fun _ -> List.hd records)) = Error J.Output_limit);
    let row = List.hd collections in
    let people = List.init 100 (fun index -> author ("p" ^ string_of_int index) "Public") in
    let include_ = ok (J.includes collection_resource ["contributors"]) in
    let page = {row with contributors=J.Many people} in
    let complete = J.body (ok (J.one ~include_ collection_resource page)) in
    let bytes = String.length complete in
    assert (J.body (ok (J.one ~max_bytes:bytes ~include_ collection_resource page)) = complete);
    assert (J.one ~max_bytes:(bytes-1) ~include_ collection_resource page = Error J.Output_limit);
    assert (J.one collection_resource {row with contributors=J.Many (author_one::people)} = Error J.Output_limit);
    assert (J.one collection_resource {row with topics=J.Many (List.init 101 string_of_int)} = Error J.Output_limit);
    assert (J.collection ~include_ collection_resource [
      {row with contributors=J.Many people};
      {row with key="extra";contributors=J.Many [author "extra" "One too many"]};
    ] = Error J.Output_limit);
    let wide = ok (J.resource ~type_:"pages" ~id:fst ~nested_includes:["writers.badge"] [
      J.include_to_many "writers" nested_person (fun (_, people) -> J.Many people);
    ]) in
    let paths = ok (J.includes wide ["writers.badge"]) in
    let authors = List.init 64 (fun index -> author (string_of_int index) "Author") in
    let batch = List.init 63 (fun index -> string_of_int index, authors) in
    ignore (ok (J.collection ~include_:paths wide batch));
    assert (J.collection ~include_:paths wide (batch @ ["extra", [List.hd authors]]) = Error J.Output_limit);
    H.text "bounded" in
  let query =
    let endpoint = ok (H.public_json_api_get ~name:"query" ~path:(local "/query")
      ~reason:"Synthetic query fixture" ~resource) in
    H.route endpoint (fun () selection -> H.json_api (ok (J.query_collection selection records))) in
  let many_query =
    let endpoint = ok (H.public_json_api_get ~name:"collection-query" ~path:(local "/collection-query")
      ~reason:"Synthetic to-many query fixture" ~resource:collection_resource) in
    H.route endpoint (fun () selection ->
      let before = !many_projected,!many_linked in
      let document = ok (J.query_collection selection collections) in
      if J.query_include_names selection = ["contributors"] then
        assert (!many_projected = fst before + 4 && !many_linked = snd before + 3);
      H.json_api document) in
  ok (H.create [
    query; many_query; nested_route;
    route "article" "/article" one;
    route "articles" "/articles" page;
    route "identifiers" "/identifiers" identifiers;
    route "sparse" "/sparse" selected;
    route "empty" "/empty" empty;
    route "minimal" "/minimal" minimal;
    route "compound" "/compound" compound;
    route "rejected" "/rejected" rejected;
    route "bounded" "/bounded" bounded
  ])

let () = Eio_main.run @@ fun env -> Eio.Switch.run @@ fun sw ->
  ok (Framework_http_bootstrap.run ~sw ~net:(Eio.Stdenv.net env)
    ~clock:(Eio.Stdenv.mono_clock env) ~port:0
    ~on_listening:(fun port -> Printf.printf "LISTENING 127.0.0.1:%d\n%!" port) api)
