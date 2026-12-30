module J = Framework_core.Json_api

let ok = Result.get_ok
let local path = ok (Framework_core.Safe_url.of_string path)
let render result = J.body (ok result)

let () =
  let calls = ref [] in
  let record name id = calls := (name ^ id) :: !calls in
  let trace () = List.rev !calls in
  let resource = ok (J.resource ~type_:"items"
    ~id:(fun id -> record "id" id; id)
    ~self:(fun id -> record "self" id; Some (local "/local")) [
    J.attribute "title" (fun id -> record "title" id; J.String "quote \"λ");
    J.relationship "owner" ~type_:"people"
      ~self:(fun id -> record "owner-self" id; Some (local "/owner"))
      (fun id -> record "owner" id; J.Present "person");
    J.attribute "active" (fun id -> record "active" id; J.Bool true);
    J.relationship_to_many "tags" ~type_:"tags"
      (fun id -> record "tags" id; J.Many ["a";"b"]);
  ]) in
  let project id =
    ["id";"tags";"owner";"self";"title";"active";"owner-self"]
    |> List.map (fun label -> label ^ id) in
  let result = render (J.collection resource ["1";"2"]) in
  assert (trace () = project "1" @ project "2");
  assert (result = {|{"data":[{"type":"items","id":"1","attributes":{"title":"quote \"λ","active":true},"relationships":{"owner":{"links":{"self":"/owner"},"data":{"type":"people","id":"person"}},"tags":{"data":[{"type":"tags","id":"a"},{"type":"tags","id":"b"}]}},"links":{"self":"/local"}},{"type":"items","id":"2","attributes":{"title":"quote \"λ","active":true},"relationships":{"owner":{"links":{"self":"/owner"},"data":{"type":"people","id":"person"}},"tags":{"data":[{"type":"tags","id":"a"},{"type":"tags","id":"b"}]}},"links":{"self":"/local"}}]}|});
  let limit = String.length result in
  for bound = 1 to limit - 1 do
    assert (J.collection ~max_bytes:bound resource ["1";"2"] = Error J.Output_limit)
  done;
  assert (render (J.collection ~max_bytes:limit resource ["1";"2"]) = result);
  calls := [];
  assert (J.collection resource ["1";"1"] = Error J.Invalid_value);
  assert (trace () = project "1" @ ["id1"]);
  calls := [];
  assert (J.collection ~max_bytes:11 resource ["1"] = Error J.Output_limit);
  assert (trace () = ["id1";"tags1";"owner1";"self1"]);
  calls := [];
  assert (J.collection resource (List.init 101 string_of_int) = Error J.Output_limit);
  assert (trace () = []);
  let fields = ok (J.fieldset resource ["title";"active"]) in
  let sparse = render (J.collection ~fields resource ["1"]) in
  assert (trace () = ["id1";"self1";"title1";"active1"]);
  assert (sparse = {|{"data":[{"type":"items","id":"1","attributes":{"title":"quote \"λ","active":true},"links":{"self":"/local"}}]}|});
  calls := [];
  let failed = ok (J.resource ~type_:"items" ~id:Fun.id [
    J.attribute "broken" (fun id -> record "broken" id; J.String (String.make 4097 'a'));
    J.attribute "later" (fun id -> record "later" id; J.Null);
  ]) in
  assert (J.collection failed ["1";"2"] = Error J.Invalid_value);
  assert (trace () = ["broken1"])

let () =
  let resource = ok (J.resource ~type_:"items" ~id:fst [
    J.attribute "text" (fun (_,text) -> J.String text);
  ]) in
  let maximum_id = String.make 128 'i' and maximum_text = String.make 4096 't' in
  ignore (ok (J.collection resource [maximum_id, maximum_text]));
  assert (J.collection resource [maximum_id ^ "x", maximum_text] = Error J.Invalid_value);
  assert (J.collection resource [maximum_id, maximum_text ^ "x"] = Error J.Invalid_value);
  assert (J.collection resource [maximum_id, "\255"] = Error J.Invalid_value);
  let rows = List.init 100 (fun index -> string_of_int index, "") in
  ignore (ok (J.collection resource rows));
  assert (J.collection resource (("extra", "") :: rows) = Error J.Output_limit);
  let maximum_link = "/" ^ String.make 2047 'l' in
  let links path = J.links ~next:(local path) () in
  ignore (ok (J.collection ~links:(links maximum_link) resource []));
  assert (J.collection ~links:(links (maximum_link ^ "x")) resource [] = Error J.Invalid_value);
  let long_rows = List.map (fun (id,_) -> id, maximum_text) rows in
  assert (J.collection ~max_bytes:262144 resource long_rows = Error J.Output_limit);
  assert (match J.collection ~max_bytes:262145 resource [] with
    | exception Invalid_argument _ -> true
    | _ -> false);
  print_endline "JSON:API encoder bytes, projection order, early refusal and document ceilings verified."
