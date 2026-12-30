module J = Framework_core.Json_api
module Page = J.Paged
module Url = Framework_core.Safe_url

let ok = Result.get_ok
let path = ok (Url.of_string "/articles")
let person = ok (J.resource ~type_:"people" ~id:Fun.id
  [J.attribute "name" (fun id -> J.String id)])
let resource = ok (J.resource ~type_:"articles" ~id:Fun.id [
  J.attribute "title" (fun id -> J.String id);
  J.include_to_one "author" person (fun id -> J.Loaded ("writer-" ^ id));
])
let declaration = ok (Page.make ~path ~default_per_page:2 ~max_per_page:5 resource)
let admit raw = Page.admit declaration (Some raw)
let query_of_link href =
  let value = Url.to_string href in
  let start = String.index value '?' + 1 in
  Some (String.sub value start (String.length value - start))

let () =
  let default = ok (Page.admit declaration None) in
  assert (Page.page default = 1 && Page.per_page default = 2);
  let request = ok (admit "fields[people]=&include=author&page[number]=%32&fields[articles]=author,title&page[size]=1") in
  assert (Page.page request = 2 && Page.per_page request = 1);
  let href = ok (Page.link request ~page:3) in
  assert (Url.to_string href = "/articles?page%5Bnumber%5D=3&page%5Bsize%5D=1&fields%5Barticles%5D=author%2Ctitle&fields%5Bpeople%5D=&include=author");
  let next = ok (Page.admit declaration (query_of_link href)) in
  assert (Page.page next = 3 && Page.per_page next = 1);
  assert (J.body (ok (J.query_collection (Page.selection request) ["b"])) =
          J.body (ok (J.query_collection (Page.selection next) ["b"])));
  List.iter (fun raw -> assert (Result.is_error (admit raw))) [
    ""; "page=2"; "per_page=3"; "page[number]=2&per_page=3";
    "page[number]=2&page%5Bnumber%5D=3";
    "page[number]=0"; "page[number]=01"; "page[number]=10001"; "page[number]=+2";
    "page[number]=99999999999999999999999999"; "page[size]=6"; "page%5Bsize%5D=%";
    "include=author&fields[articles]=title"; "fields[articles]=secret";
    String.make 4097 'x';
  ];
  assert (Result.is_error (J.query resource (Some "page[number]=2")));
  assert (Result.is_error (Page.link request ~page:10_001));
  let empty = ok (admit "include=&fields[articles]=&fields[people]=") in
  let href = Url.to_string (ok (Page.link empty ~page:1)) in
  assert (href = "/articles?page%5Bnumber%5D=1&page%5Bsize%5D=2&fields%5Barticles%5D=&fields%5Bpeople%5D=&include=");
  assert (J.body (ok (J.query_collection (Page.selection empty) [])) = "{\"data\":[],\"included\":[]}");
  let fixed = List.init 29 (fun n -> Printf.sprintf "f%02d%s" n (String.make 61 'x')) in
  let stem = "/articles?page%5Bnumber%5D=10000&page%5Bsize%5D=5&fields%5Barticles%5D=" in
  let names tail = fixed @ [String.make tail 'z'] in
  let length tail = String.length (stem ^ String.concat "%2C" (names tail)) in
  let size = 2048 - length 0 in
  let at_limit = names size and past_limit = names (size + 1) in
  let wide = ok (J.resource ~type_:"articles" ~id:Fun.id
    (List.map (fun name -> J.attribute name (fun _ -> J.Null)) past_limit
     @ [J.attribute (List.nth at_limit 29) (fun _ -> J.Null)])) in
  let wide = ok (Page.make ~path ~default_per_page:5 ~max_per_page:5 wide) in
  let fields names = "fields[articles]=" ^ String.concat "," names in
  let admitted = ok (Page.admit wide (Some (fields at_limit))) in
  let href = ok (Page.link admitted ~page:10_000) in
  assert (String.length (Url.to_string href) = 2048);
  let last = ok (Page.admit wide (query_of_link href)) in
  assert (Page.page last = 10_000 && Page.per_page last = 5);
  assert (Result.is_ok (J.query_collection ~links:(J.links ~self:href ()) (Page.selection last) []));
  assert (Result.is_error (Page.admit wide (Some (fields past_limit))));
  print_endline "JSON:API paging admits exact fields and bounds through its longest generated link"
