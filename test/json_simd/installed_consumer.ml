module J = Framework_core.Json_api
let resource = Result.get_ok (J.resource ~type_:"items" ~id:(fun _ -> "x")
  [J.attribute "value" (fun s -> J.String s)])
let () =
  let text = String.make 4096 'a' in
  let body = J.body (Result.get_ok (J.one resource text)) in
  let expected = {|{"data":{"type":"items","id":"x","attributes":{"value":"|} ^ text ^ {|"}}}|} in
  if body <> expected then failwith "installed output mismatch";
  if J.one resource "\255" <> Error J.Invalid_value then failwith "installed UTF-8 admission";
  if J.one ~max_bytes:64 resource text <> Error J.Output_limit then failwith "installed bound";
  print_endline "Installed bounded encoder passed."
