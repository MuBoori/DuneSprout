module Text = String
module H = Framework_http.Http
module Form = Framework_view.View.Form
let _profile_form =
  let display_name = Option.get (Form.text ~name:"display_name" ~label:"Display name"
    ~value:"A & B" ~error:"Use your full name." ()) in
  Option.get (Form.make ~submit:"Save profile" [display_name])
let _public_rich_text = Framework_view.View.(Rich_text.V1.inline
  (Result.get_ok (Rich_text.V1.sanitize {|<a href="/"><strong>Home</strong></a>|})))
let _validated_quantity =
  let module Form_input = Framework_core.Validation in
  let module Domain = Framework_core.Domain_validation in
  let quantity = Form_input.required "quantity" (Form_input.integer ~min:1 ~max:9) in
  let available = Domain.on_field ~field:"quantity" ~code:Domain.Conflict (fun ~context:limit count ->
    Ok (if count <= limit then Some count else None)) in
  Result.get_ok (Domain.for_form quantity available ~context:3 ["quantity", "2"])
let _localized_route =
  let module T = Framework_core.Translation in
  let en = Option.get (T.locale "en") in
  let label = Option.get (T.message ~key:"stock" T.End) in
  let catalog = Option.get (T.catalog ~fallback:en [T.entry label [en,"Available"]]) in
  let path = Result.get_ok (Framework_core.Safe_url.of_string "/stock") in
  let group = Result.get_ok (H.Route_group.make ~name:"catalog" ~prefix:path ()) in
  let endpoint = Result.get_ok (H.Route_group.public_language_get group ~name:"status" ~path
    ~reason:"Public availability") in
  H.route endpoint (fun () preferences ->
    H.localized_text (Option.get (T.render_preferred catalog ~preferences label ())))
let () =
  let module C = Framework_core.Collection in
  let entries = ["pending", 2; "done", 4; "pending", 3] in
  let totals = C.group_by ~compare:String.compare ~key:fst entries
    |> C.map (fun (state, rows) -> state, C.reduce ~init:0 (fun total (_, n) -> total + n) rows) in
  if totals <> ["pending", 5; "done", 4] then failwith "unexpected collection order"

let response : H.response = H.text (Text.trim " ready ")
let endpoint = Result.get_ok (H.public_get ~name:"ready" ~path:(Result.get_ok (Framework_core.Safe_url.of_string "/")) ~reason:"fixture")
let registry = Result.get_ok (H.create [H.route endpoint (fun () () -> response)])
let () = match H.routes registry with
  | [{ H.name; meth = H.Get; access = H.Public _; _ } as entry] when entry.H.path = "/" -> print_endline name
  | _ -> failwith "unexpected metadata"
