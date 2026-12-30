module H = Framework_http.Http
type choice = Approved | Public
let select approved choice = match choice, approved with
  | Approved, Some reply -> reply
  | Public, _ | Approved, None -> H.text "public selector"

let observe left right = left = right, compare left right, Hashtbl.hash left = Hashtbl.hash right
