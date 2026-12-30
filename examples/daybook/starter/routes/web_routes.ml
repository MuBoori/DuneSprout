module H = Framework_http.Http
module T = Framework_core.Translation

let ( let* ) = Option.bind
let rec traverse f = function
  | [] -> Some []
  | x :: xs ->
      let* y = f x in
      let* ys = traverse f xs in
      Some (y :: ys)

let localized_pages assets =
  let* en = T.locale "en" in
  let* ar = T.locale "ar-EG" in
  let language locale prefix suffix other =
    let open Lang in
    let routines = [
      "home", "", 5, home, home_title, [home_first; home_second; home_third];
      "focus", "/focus", 25, focus, focus_title, [focus_first; focus_second; focus_third];
      "review", "/review", 5, review, review_title, [review_first; review_second; review_third]
    ] in
    let url base path = Result.to_option (Framework_core.Safe_url.of_string
      (if base = "" && path = "" then "/" else base ^ path)) in
    let page (key,path,count,_,title,steps) =
      let* route = url prefix path in
      let* switch = url other path in
      let link (name,target,_,caption,_,_) =
        let* destination = url prefix target in
        Some (caption locale, if key = name then None else Some destination)
      in
      let* links = traverse link routines in
      let document = Home_page.render assets ~brand:(brand locale) ~title:(title locale)
        ~steps:(List.map (fun step -> step locale) steps) ~footer:(footer locale)
        ~duration:(minutes locale ~count) ~switch:(Lang.language locale,switch) ~links in
      Some (key ^ ".index" ^ suffix, route, document)
    in
    traverse page routines
  in
  let* english = language en "" "" "/ar" in
  let* arabic = language ar "/ar" ".ar" "" in
  Some (english @ arabic)

let make ?assets ~bind extra =
  let endpoint (name,path,document) =
    let* route = Result.to_option (H.public_get ~name ~path
      ~reason:"Read-only daily routine with no personal data") in
    Some (bind route (fun request () () ->
      match H.call_request request () with
      | Ok _ -> H.html document
      | Error H.Closed -> H.text ~status:503 "Service unavailable"))
  in
  match Option.bind (localized_pages assets) (traverse endpoint) with
  | None -> Error ()
  | Some pages -> Result.map_error (fun _ -> ()) (H.create (pages @ extra))
