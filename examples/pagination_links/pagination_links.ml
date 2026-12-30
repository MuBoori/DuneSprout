module Url = Framework_core.Safe_url
module Pages = Framework_db.Query.Pagination
module J = Framework_core.Json_api

type t = {
  first : Url.t;
  current : Url.t;
  previous : Url.t option;
  next : Url.t option;
  last : Url.t option;
}

let ( let* ) = Result.bind

let build make_link (page : _ Pages.simple) last_number =
  let link number = make_link ~page:number ~per_page:page.per_page in
  let optional = function
    | None -> Ok None
    | Some number -> Result.map Option.some (link number) in
  let* first = link 1 in
  let* current = link page.current_page in
  let* previous = optional page.previous_page in
  let* next = optional page.next_page in
  let* last = optional last_number in
  Ok { first; current; previous; next; last }

let simple ~base page = build (Url.with_page base) page None

let build_counted make_link (result : _ Pages.counted) =
  let last_number =
    if result.last_page > Int64.of_int max_int then None
    else
      let page = Int64.to_int result.last_page in
      match Pages.request ~page ~per_page:result.page.per_page with
      | Ok _ -> Some page
      | Error _ -> None in
  build make_link result.page last_number

let counted ~base result = build_counted (Url.with_page base) result
let simple_for endpoint page = build (Framework_http.Http.page_link endpoint) page None
let counted_for endpoint result = build_counted (Framework_http.Http.page_link endpoint) result

let json_api request (page : _ Pages.simple) generate =
  if page.current_page <> J.Paged.page request || page.per_page <> J.Paged.per_page request then
    Error "page result does not match the admitted request"
  else
    let link ~page ~per_page:_ =
      Result.map_error (fun _ -> "page is outside the admitted JSON:API route") (J.Paged.link request ~page) in
    Result.map (fun result ->
      J.links ~self:result.current ~first:result.first ?prev:result.previous ?next:result.next ?last:result.last ())
      (generate link)

let simple_json_api request page = json_api request page (fun link -> build link page None)
let counted_json_api request (result : _ Pages.counted) =
  json_api request result.page (fun link -> build_counted link result)
