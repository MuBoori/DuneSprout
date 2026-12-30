open Framework_http
open Framework_http_internal

module Group = Http.Route_group
module Browser = Reply.Browser_output

let url value = Result.get_ok (Framework_core.Safe_url.of_string value)
let okay = Result.get_ok

let routes ?(broken_destination=false) () =
  let workspace = okay (Group.make ~name:"workspace" ~prefix:(url "/work") ()) in
  let reports = okay (Group.make ~parent:workspace ~name:"reports" ~prefix:(url "/reports") ()) in
  let index = okay (Group.public_get reports ~name:"index" ~path:(url "/") ~reason:"Reports index") in
  let item = okay (Group.public_numeric_get reports ~name:"item" ~prefix:(url "/items")
    ~parameter:"item_id" ~reason:"Numbered report") in
  let pages = okay (Group.public_paged_get reports ~name:"page" ~path:(url "/page")
    ~reason:"Paged reports" ~default_per_page:10) in
  let member group ~name ~path =
    okay (Group.target group ~name ~path:(url path)) in
  let view_name,view_path = member reports ~name:"private" ~path:"/private" in
  let post_name,post_path = member reports ~name:"change" ~path:"/change" in
  let target_name,target_path = if broken_destination then member workspace ~name:"private" ~path:"/private"
    else view_name,view_path in
  let action = okay (Declaration.browser_destination ~role:Action_post ~name:post_name ~path:post_path)
  and destination = okay (Declaration.browser_destination ~role:Redirect_get ~name:target_name ~path:target_path) in
  let view = okay (Declaration.protected_read ~meth:Get ~name:view_name ~path:view_path ~policy:"reports.member")
  and change = okay (Declaration.protected_post ~name:post_name ~path:post_path ~policy:"reports.member") in
  let with_frame _ run = run () in
  let authenticated request = Ingress.cookie_field request = Ingress.One "fixture=member" in
  let view = Contract.bind_linked_browser view ~serves:Redirect_get ~uses:[action] ~with_frame
    ~prepare:(fun _ input -> if authenticated input then Ok ((), ()) else Error Forbidden) in
  let change = Contract.bind_linked_browser change ~serves:Action_post ~uses:[destination] ~with_frame
    ~prepare:(fun scope input ->
      if not (authenticated input) then Error Forbidden else
      match Ingress.urlencoded input ~max_bytes:32 ~max_fields:1 with
      | Ok ["_token","fixture-confirmed"] ->
          let target = Option.get (Browser.clean_target destination) in
          Reply.stage_browser scope (fun attempt ->
            Ok (Reply.unchanged_cookies attempt (fun () -> Ok (Browser.clean_redirect target))))
          |> Result.map (fun response -> (),response)
          |> Result.map_error (fun _ -> Contract.Forbidden)
      | _ -> Error Forbidden) in
  [Http.route index (fun () () -> Http.text "reports");
   Http.route_numeric item (fun () id ->
     Http.text (Framework_core.Safe_url.to_string (Http.numeric_link item id)));
   Http.route pages (fun () page ->
     Http.text (Printf.sprintf "%d/%d" page.page page.per_page));
   Http.route view (fun () () -> Http.text "private report");
   Http.route change (fun () response -> response)]
