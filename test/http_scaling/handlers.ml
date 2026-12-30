module H = Framework_http.Http
module J = Framework_core.Json_api
let ok = Result.get_ok
let local value = ok (Framework_core.Safe_url.of_string value)
type record = { id : string; name : string; value : int64 }
let records = List.init 16 (fun i ->
  {id=string_of_int (i+1);name="item " ^ string_of_int (i+1);value=Int64.of_int (i+1)})
let resource = ok (J.resource ~type_:"items" ~id:(fun row -> row.id) [
  J.attribute "name" (fun row -> J.String row.name);
  J.attribute "active" (fun _ -> J.Bool true);
  J.attribute "value" (fun row -> J.Int row.value)])
let app count =
  let ordinary name path handler =
    let endpoint = ok (H.public_get ~name ~path:(local path) ~reason:"Disposable local routing benchmark") in
    H.route endpoint (fun () () -> handler ()) in
  let text = List.init count (fun i ->
    ordinary ("text." ^ string_of_int i) ("/api/text/" ^ string_of_int i)
      (fun () -> H.text (String.make 128 'x'))) in
  let numeric = ok (H.public_numeric_get ~name:"items.show" ~prefix:(local "/api/items")
    ~parameter:"id" ~reason:"Disposable local routing benchmark") in
  ok (H.create (text @ [
    H.route_numeric numeric (fun () id -> H.text ("item:" ^ Int64.to_string (H.Numeric_id.to_int64 id)));
    ordinary "items.json" "/api/json" (fun () -> H.json_api (ok (J.collection ~max_bytes:16384 resource records)))]))
