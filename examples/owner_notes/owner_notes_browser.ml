open Account_page
module N = Owner_notes
module V = Framework_core.Validation
module E = Framework_core.Recipient_form.Extended

let render ~pool grant form =
  let* notes = terminal (N.list ~pool grant) in
  let* body = text "body" "New note" in
  let* create = form "create" "Add note" [body] in
  let rec actions readonly acc = function
    | [] ->
        let paragraphs = match notes,readonly with
          | [],_ -> ["No notes."]
          | _,[] -> []
          | _ -> "Read-only notes, listed from 1" :: List.rev readonly in
        Ok (paragraphs, List.rev acc)
    | (note:N.note) :: rest ->
        let* id = hidden "id" note.id in
        let* revision = hidden "revision" note.revision in
        if N.can_update note then
          let* body = fixed (F.text ~name:"body" ~label:"Note" ~value:note.body ()) in
          let* update = form "update" "Save note" [id;revision;body] in
          let* delete = form "delete" "Delete note" [id;revision] in
          actions readonly (delete::update::acc) rest
        else
          let label = Printf.sprintf "Delete read-only note %d" (List.length readonly + 1) in
          let* delete = form "delete" label [id;revision] in
          actions (note.body::readonly) (delete::acc) rest in
  actions [] [create] notes

let build_routes read_admission ~pool ~select ~with_frame ~current =
  let digits = 19 in
  let selector name = V.required name (V.string ~max_length:digits) in
  let key = V.map2 (fun id revision -> N.key ~id ~revision) (selector "id") (selector "revision")
    |> V.refine_field ~field:"id" ~message:"Invalid note key" Fun.id in
  let body = V.required "body" (fun s -> Option.to_result ~none:"Invalid note" (N.body s)) in
  let with_body fields schema =
    let* limits = checked (E.declare (("body",N.max_body_bytes) :: fields)) in
    decl (A.Input.declared_form limits schema) in
  let* create = with_body [] body in
  let* update = with_body ["id",digits; "revision",digits]
    (V.map2 (fun key body -> key,body) key body) in
  let* delete = decl (A.Input.protected_form key) in
  let forms = [
    form_post "create" create (fun pool grant body -> terminal (N.create ~pool grant body));
    form_post "update" update (fun pool grant (key,body) -> terminal (N.update ~pool grant key body));
    form_post "delete" delete (fun pool grant key -> terminal (N.remove ~pool grant key));
  ] in
  Account_page.routes ?read_admission ~slug:"notes" ~title:"Private notes"
    ~introduction:"Your private notes" ~render ~forms ~pool ~select ~with_frame ~current ()

let routes = build_routes None
let routes_with_read_admission limit = build_routes (Some limit)
