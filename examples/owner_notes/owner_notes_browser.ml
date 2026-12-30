open Account_page
module N = Owner_notes

let render ~pool grant form =
  let note_actions (note:N.note) =
    let* id = hidden "id" note.id in
    let* revision = hidden "revision" note.revision in
    let* body = fixed (F.text ~name:"body" ~label:"Note" ~value:note.body ()) in
    let* update = form "update" "Save note" [id;revision;body] in
    let* delete = form "delete" "Delete note" [id;revision] in
    Ok [update;delete] in
  let* notes = terminal (N.list ~pool grant) in
  let* body = text "body" "New note" in
  let* create = form "create" "Add note" [body] in
  let rec actions acc = function
    | [] -> Ok (List.rev acc |> List.concat)
    | note :: rest -> let* forms = note_actions note in actions (forms::acc) rest in
  let* edits = actions [] notes in
  let paragraphs = if notes = [] then ["No notes."] else [] in
  Ok (paragraphs,create::edits)

let build_routes read_admission ~pool ~select ~with_frame ~current =
  let body = field N.body "body" in
  let key fields =
    let* id = field Option.some "id" fields in
    let* revision = field Option.some "revision" fields in
    input (N.key ~id ~revision) in
  let posts = [
    "create", ["body"], (fun pool grant fields ->
      let* body = body fields in terminal (N.create ~pool grant body));
    "update", ["id";"revision";"body"], (fun pool grant fields ->
      let* key = key fields in let* body = body fields in terminal (N.update ~pool grant key body));
    "delete", ["id";"revision"], (fun pool grant fields ->
      let* key = key fields in terminal (N.remove ~pool grant key));
  ] in
  Account_page.routes ?read_admission ~slug:"notes" ~title:"Private notes"
    ~introduction:"Your private notes" ~render ~posts ~pool ~select ~with_frame ~current ()

let routes = build_routes None
let routes_with_read_admission limit = build_routes (Some limit)
