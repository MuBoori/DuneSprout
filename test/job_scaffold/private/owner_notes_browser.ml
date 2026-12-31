open Account_page
module R = Note_review

let render ~pool grant form =
  let* notes = terminal (R.list ~pool grant) in
  let* body = text "body" "New note" in
  let* create = form "create" "Add note" [body] in
  let rec display lines actions = function
    | [] -> Ok (List.rev lines, List.rev actions)
    | R.Editable {id;revision;body} :: rest ->
        let* id = hidden "id" id in
        let* revision = hidden "revision" revision in
        let* body = fixed (F.text ~name:"body" ~label:"Note" ~value:body ()) in
        let* submit = form "update" "Submit for review" [id;revision;body] in
        display lines (submit :: actions) rest
    | R.Submitted {body;received} :: rest ->
        let label = if received then "Receipt ready" else "Receipt pending" in
        display ((body ^ " · " ^ label) :: lines) actions rest in
  display [] [create] notes

let build_routes read_admission ~pool ~select ~with_frame ~current =
  let posts = [
    "create", ["body"], (fun pool grant fields ->
      let* value = field Owner_notes.body "body" fields in
      terminal (Owner_notes.create ~pool grant value));
    "update", ["id";"revision";"body"], (fun pool grant fields ->
      let* id = field positive "id" fields in
      let* revision = field positive "revision" fields in
      let* edit = field R.edit "body" fields in
      terminal (R.submit ~pool grant ~id ~revision edit));
  ] in
  Account_page.routes ?read_admission ~slug:"notes" ~title:"Private notes"
    ~introduction:"Your private notes" ~render ~posts ~pool ~select ~with_frame ~current ()

let routes = build_routes None
let routes_with_read_admission limit = build_routes (Some limit)
