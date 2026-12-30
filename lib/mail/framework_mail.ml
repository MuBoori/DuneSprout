include Mail_capability

let compose_localized ~catalog ~locale ~from ~to_ ~date ~subject:subject_template ~body
    ?reply_to ?attachments () =
  let module T = Framework_core.Translation in
  let module V = Framework_view.View in
  match T.render_pair catalog ~locale subject_template body with
  | None -> Error Invalid_text
  | Some (heading, content) ->
      let title = T.text heading in
      match subject title with
      | None -> Error Invalid_text
      | Some subject ->
          let text = T.text content in
          let html = html ~title [V.p [V.text text]] in
          compose ~from ~to_ ~date ~subject ?reply_to ~text ~html ?attachments ()
