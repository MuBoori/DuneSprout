open Account_page
module R = Note_review
module V = Framework_core.Validation
module E = Framework_core.Recipient_form.Extended

let render ~pool grant form =
  let* notes = terminal (R.list ~pool grant) in
  let* body = text "body" "New note" in
  let* create = form "create" "Add note" [body] in
  (* Ten full-size notes and at most three group labels fit the page budget. *)
  let group title = function [] -> [] | bodies -> title :: List.rev bodies in
  let rec display withheld pending ready actions = function
    | [] -> Ok (group "Submission unavailable" withheld @ group "Receipt pending" pending
                @ group "Receipt ready" ready, List.rev actions)
    | R.Read_only body :: rest -> display (body::withheld) pending ready actions rest
    | R.Editable {id;revision;body} :: rest ->
        let* id = hidden "id" id in
        let* revision = hidden "revision" revision in
        let* body = fixed (F.text ~name:"body" ~label:"Note" ~value:body ()) in
        let* submit = form "update" "Submit for review" [id;revision;body] in
        display withheld pending ready (submit :: actions) rest
    | R.Submitted {body;received=false} :: rest -> display withheld (body::pending) ready actions rest
    | R.Submitted {body;received=true} :: rest -> display withheld pending (body::ready) actions rest in
  display [] [] [] [create] notes

let build_routes read_admission ~pool ~select ~with_frame ~current =
  let required name parse = V.required name (fun s -> Option.to_result ~none:"Invalid field" (parse s)) in
  let declare fields schema =
    let* limits = checked (E.declare (("body",Owner_notes.max_body_bytes) :: fields)) in
    decl (A.Input.declared_form limits schema) in
  let* create = declare [] (required "body" Owner_notes.body) in
  let key = V.map2 (fun id revision -> id,revision)
      (required "id" positive) (required "revision" positive) in
  let* update = declare ["id",19;"revision",19]
      (V.map2 (fun key edit -> key,edit) key (required "body" R.edit)) in
  let forms = [
    form_post "create" create (fun pool grant body -> terminal (Owner_notes.create ~pool grant body));
    form_post "update" update (fun pool grant ((id,revision),edit) ->
      terminal (R.submit ~pool grant ~id ~revision edit));
  ] in
  Account_page.routes ?read_admission ~slug:"notes" ~title:"Private notes"
    ~introduction:"Your private notes" ~render ~forms ~pool ~select ~with_frame ~current ()

let routes = build_routes None
let routes_with_read_admission limit = build_routes (Some limit)
