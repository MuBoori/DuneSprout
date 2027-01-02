module Form = Framework_core.Recipient_form
module Extended = Form.Extended

let declare fields = Result.get_ok (Extended.declare fields)

let () =
  (* A larger declaration must leave the compact defaults unchanged. *)
  assert (Form.check_names ["a"; "b"; "c"] = Ok ());
  assert (Form.check_names ["a"; "b"; "c"; "d"] = Error Form.Too_many_fields);
  assert (Form.max_value_bytes = 64 && Form.max_body_bytes = 4096);
  assert (Extended.max_total_value_bytes = 2048 && Extended.max_body_bytes = 8192);
  let longest = String.make 32 'a' in
  assert (Extended.accepts (declare [longest, 1]) [longest, "x"]);
  assert (Extended.declare [longest ^ "b", 1] = Error (Extended.Name Form.Invalid_name));
  let names = ["a"; "b"; "c"; "d"; "e"; "f"; "g"; "h"] in
  let maximum = declare (List.map (fun name -> name, 256) names) in
  let value = String.concat "" (List.init 64 (fun _ -> "🌱")) in
  let values = List.rev_map (fun name -> name, value) names in
  assert (String.length value = 256);
  assert (Extended.accepts maximum values);
  assert (Extended.names maximum = names);
  assert (not (Extended.accepts maximum ["a", "x"; "a", "y"]));
  assert (not (Extended.accepts maximum ["owner", "1"]));
  assert (not (Extended.accepts maximum [Form.csrf_field, "x"]));
  assert (not (Extended.accepts maximum ["a", String.sub value 0 255]));
  for limit = 0 to 256 do
    let limits = declare ["subject", limit; "detail", 256] in
    let exact = String.make limit 'a' in
    assert (Extended.accepts limits ["subject", exact; "detail", value]);
    (* Spare bytes in another field must not enlarge the declared cap. *)
    assert (not (Extended.accepts limits ["subject", exact ^ " "]));
    if limit >= 2 then begin
      let prefix = String.make (limit - 2) 'a' in
      assert (Extended.accepts limits ["subject", prefix ^ "é"]);
      assert (not (Extended.accepts limits ["subject", prefix ^ "€"]))
    end
  done
