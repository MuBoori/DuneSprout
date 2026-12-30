open Framework_http_internal
module H = Framework_http.Http
module D = Declaration
module B = Reply.Browser_output
module F = Framework_view.View.Form
module A = Account_service
module G = A.Recipient
module N = Framework_notifications
module P = Notice_publisher
module Pg = Framework_db.Postgres
module V = Framework_core.Validation
module J = Framework_core.Json_api
module Messages = Framework_core.Validation_messages
let ( let* ) = Result.bind
type start_error = Invalid_configuration | Services_unavailable
type t = {pool:Pg.pool; publisher:P.t}

let with_local ~stdenv ~domain_mgr ~uri jobs run =
  let* config = Pg.Config.local_runtime ~user:"framework_notice_app" ~uri ()
    |> Result.map_error (fun _ -> Invalid_configuration) in
  let ( let@ ) acquire callback =
    let* result = acquire (fun value -> Ok (callback value))
      |> Result.map_error (fun _ -> Services_unavailable) in result in
  let@ pool = Pg.with_pool ~stdenv config in
  let@ runtime = Framework_crypto_bootstrap.with_runtime ~domain_mgr ~workers:1 ~max_waiting:8 in
  let* publisher = P.bind ~pool ~runtime jobs |> Result.map_error (fun _ -> Invalid_configuration) in
  run {pool;publisher}

let checked result = Result.map_error (fun _ -> H.Invalid_declaration) result
let required value = Option.to_result ~none:H.Invalid_declaration value
let fail = function
  | N.Denied | Closed -> Reply.Denied | Invalid_input -> Invalid_input
  | Conflict -> Conflict | Full | Commit_unknown | Indeterminate | Unavailable -> Unavailable
let terminal result = Result.map_error fail result
let lawful value = Option.to_result ~none:Reply.Invalid_input value
let fixed value = Option.to_result ~none:Reply.Unavailable value
let label = function N.Summary_ready -> "Your summary is ready" | Announcement_available -> "An announcement is available"
let filter_name = function N.All -> "all" | Unread_only -> "unread" | Read_only -> "read"
let filters = V.choices (List.map (fun filter -> filter_name filter, filter)
    [N.All; N.Unread_only; N.Read_only])
let filter_issue = Option.get (Messages.key ~path:["filter"] ~code:Invalid_choice)
let filter_messages =
  let locale language = Option.get (Messages.locale language) in
  let en,fr = locale "en",locale "fr" in
  Option.get (Messages.catalog ~fallback:en [
    en,[filter_issue,"Choose all, unread, or read."];
    fr,[filter_issue,"Choisissez « all », « unread » ou « read »."];
  ])
let messages input = Messages.select filter_messages ~accept_language:(Ingress.accept_language input)

let request_schema =
  let required name parse =
    V.required name (fun value -> Option.to_result ~none:"Invalid value." (parse value)) in
  V.map2 (fun request content -> request,content)
    (required "request" N.request_id_of_string)
    (required "content" Notice_capability.decode)
let request_form = Option.get (A.Input.protected_form request_schema)
let page_criteria =
  let module J = Framework_core.Structured_json in
  let filter = J.string ~max_bytes:32 () in
  let cursor = J.tagged ~tag:"kind" [
    "start",J.pure None;
    "before",J.map Option.some (J.required "id" (J.refine N.id_of_string (J.string ~max_bytes:43 ())))
  ] in
  J.object_ (J.map2 (fun filter before -> filter,before) (J.required "filter" filter) (J.required "cursor" cursor))

let notice_resource =
  let notice_id (item : N.item) = N.id_to_string item.id in
  (* The inbox repository exposes delivered items only. The receipt projection
     uses the notice's public key and exposes no internal receipt identifier. *)
  let template = Result.get_ok (J.resource ~type_:"notice-templates"
    ~id:Notice_capability.encode []) in
  let delivery = Result.get_ok (J.resource ~type_:"deliveries"
    ~id:(fun (item,_) -> notice_id item) [
    J.attribute "status" (fun _ -> J.String "delivered");
    J.include_to_one "template" template (fun ((item : N.item), requested) ->
      if requested then J.Loaded item.content else J.Not_loaded)
  ]) in
  Result.get_ok (J.resource ~type_:"notices" ~id:(fun (item,_) -> notice_id item)
    ~nested_includes:["delivery.template"] [
    J.attribute "content" (fun ((item : N.item),_) -> J.String (Notice_capability.encode item.content));
    J.attribute "state" (fun ((item : N.item),_) -> J.String (match item.state with N.Read -> "read" | Unread -> "unread"));
    J.include_to_one "delivery" delivery (fun record -> J.Loaded record)
  ])

let routes_for ~pagination ~live ~select ~with_frame ~current =
  let module Group = H.Route_group in
  let* account_path = checked (Framework_core.Safe_url.of_string "/account") in
  let* inbox_path = checked (Framework_core.Safe_url.of_string "/inbox") in
  let* account = Group.make ~name:"accounts" ~prefix:account_path () in
  let* inbox = Group.make ~parent:account ~name:"inbox" ~prefix:inbox_path () in
  let catalog role name path make =
    let* child = checked (Framework_core.Safe_url.of_string path) in
    let* name,path = Group.target inbox ~name ~path:child in
    let* destination = checked (D.browser_destination ~role ~name ~path) in
    let* decl = checked (make ~name ~path) in Ok (destination,decl) in
  let post suffix = catalog Action_post suffix ("/" ^ suffix) (D.protected_post ~policy:"accounts.authenticated") in
  let* home,home_get = catalog Redirect_get "home" "/" (D.protected_read ~meth:Get ~policy:"accounts.authenticated") in
  let* resources,resources_get = catalog Redirect_get "resources" "/resources"
    (D.protected_json_api_get ~policy:"accounts.authenticated" ~query:(J.query_contract notice_resource)) in
  let* paged_resources =
    if not pagination then Ok None else
    Result.map Option.some (catalog Redirect_get "paged_resources" "/resources/pages"
      (D.protected_paged_json_api_get ~policy:"accounts.authenticated" ~resource:notice_resource
        ~default_per_page:12 ~max_per_page:16)) in
  let* page,page_post = post "page" in
  let* mark,mark_post = post "read" in
  let* request,request_post = post "request" in
  let* preview,preview_post = post "preview" in
  let* status,status_post = post "status" in
  let pages = [mark;page;request;preview;status] in
  let* target = required (B.clean_target home) in
  let* mark_action = required (B.action_destination mark) in
  let* request_action = required (B.action_destination request) in
  let* preview_action = required (B.action_destination preview) in
  let* status_action = required (B.action_destination status) in
  let* layout = required (B.layout ~title:"Inbox" ~introduction:"Your notifications") in
  let rec map f = function [] -> Ok [] | x::xs -> let* value = f x in let* rest = map f xs in Ok (value::rest) in
  let action destination label fields = fixed (B.action ~label ~destination ~fields) in
  let page_action ~submit ~filter ~cursor =
    let* before = fixed (F.hidden ~name:"before" ~value:cursor) in
    let* form = fixed (F.make ~submit [filter;before]) in
    fixed (B.named_action ~destinations:pages ~name:(D.browser_name page) form) in
  let page_form filter before submit =
    let cursor = Option.fold ~none:"start" ~some:N.id_to_string before in
    let* filter = fixed (F.hidden ~name:"filter" ~value:(filter_name filter)) in
    page_action ~submit ~filter ~cursor in
  let invalid_filter attempt grant localized =
    let* message = fixed (Messages.message localized filter_issue) in
    let* filter = fixed (F.text ~name:"filter" ~label:"Filter" ~error:message ()) in
    let* action = page_action ~submit:"Apply filter" ~filter ~cursor:"start" in
    let* document = fixed (B.actions_form layout ~paragraphs:[] [action]) in
    let* approved = G.approve_form grant document in
    Ok (Account_browser.form_plan attempt approved) in
  let render live attempt grant filter before =
    let* listing = Notice_account.with_inbox ~pool:live.pool grant (fun inbox ->
      terminal (N.list inbox filter ~before ~limit:12)) in
    let* marks = map (fun (item:N.item) ->
      action mark_action ("Mark as read: " ^ label item.content) ["id",N.id_to_string item.id])
      (List.filter (fun (item:N.item) -> item.state = N.Unread) listing.items) in
    let entries = List.map (fun (item:N.item) ->
      (if item.state = N.Unread then "Unread: " else "Read: ") ^ label item.content) listing.items in
    let* filters = map (fun (f,title) -> page_form f None title)
      [N.All,"All notifications";Unread_only,"Unread";Read_only,"Read"] in
    let* more = match listing.next with None -> Ok []
      | Some _ -> Result.map List.singleton (page_form filter listing.next "Next page") in
    let* requests = map (fun content ->
      let* id = terminal (P.fresh_request live.publisher) in
      let fields = ["request",Notice_capability.request_id_to_string id;"content",Notice_capability.encode content] in
      let title = match content with N.Summary_ready -> "summary" | Announcement_available -> "announcement" in
      let* send = action request_action ("Request " ^ title ^ " notification") fields in
      let* preview = action preview_action ("Validate " ^ title ^ " request") fields in
      let* check = action status_action ("Check " ^ title ^ " request") fields in Ok [send;preview;check])
      [N.Summary_ready;Announcement_available] in
    let* document = fixed (B.actions_form layout ~paragraphs:(if entries=[] then ["No notifications on this page."] else entries)
      (marks @ filters @ more @ List.concat requests)) in
    let* approved = G.approve_form grant document in Ok (Account_browser.form_plan attempt approved) in
  let bind declaration dest uses prepare =
    let stage scope input =
      let result = Reply.stage_browser scope (fun attempt -> match live,current () with
        | Some live,Some service -> prepare live service scope attempt input
        | _ -> Error Reply.Unavailable) in
      Result.map (fun response -> (),response) result |> Result.map_error (fun _ -> Contract.Forbidden) in
    H.route (Contract.bind_linked_browser declaration ~serves:(D.browser_role dest) ~uses ~with_frame ~prepare:stage) select in
  let change expected f live service scope attempt input =
    let* input,values = A.Input.recipient_change ~expected scope attempt input in
    G.with_change ~pool:live.pool service scope attempt input (fun grant -> f live attempt grant values) in
  let check publisher (grant : G.read G.grant) (request,content) =
    let* allowed = terminal (P.allows_content publisher grant request content) in
    if allowed then Ok () else Error Reply.Conflict in
  let detail attempt text =
    let* value = fixed (B.projection text) in
    Ok (Reply.unchanged_cookies attempt (fun () -> Ok (B.private_read (B.private_detail layout value)))) in
  let invalid_preview attempt fields =
    let* issues = map (function
      | "request" -> Ok ("Request", "Return to the inbox to start a new request.")
      | "content" -> Ok ("Notification", "Choose summary or announcement.")
      | _ -> Error Reply.Invalid_input) fields in
    let* document = fixed (B.private_form_feedback layout ~issues ~return_to:target
      ~return_label:"Back to inbox") in
    Ok (Reply.unchanged_cookies attempt (fun () -> Ok (B.private_read document))) in
  let jump attempt = Ok (Reply.unchanged_cookies attempt (fun () -> Ok (B.clean_redirect target))) in
  let send live attempt grant ((request,content) as input) =
    let* () = check live.publisher (G.read_only grant) input in
    match P.with_sender live.publisher grant (fun sender -> N.publish sender request content) with
    | Error N.Commit_unknown ->
        let fields = ["request",Notice_capability.request_id_to_string request;
                      "content",Notice_capability.encode content] in
        let* check = action status_action "Check this request" fields in
        let* document = fixed (B.actions_form layout
          ~paragraphs:["The request outcome is unknown. Check its current status."] [check]) in
        let* approved = G.approve_form (G.read_only grant) document in
        Ok (Account_browser.form_plan attempt approved)
    | Error error -> Error (fail error)
    | Ok _ -> jump attempt in
  let observe live attempt grant values =
    let* request,content = V.decode request_schema values |> Result.map_error (fun _ -> Reply.Invalid_input) in
    let* observed = P.with_sender live.publisher grant (fun sender -> N.publication sender request content) |> terminal in
    detail attempt (if Option.is_some observed then "This request was accepted." else "This request has not been observed.") in
  let admit_resources = J.query notice_resource in
  let read_resources live service scope attempt input =
    let* decoded = A.Input.recipient_read scope attempt input in
    G.with_reader ~pool:live.pool service scope attempt decoded (fun grant ->
      let* output = match admit_resources (Ingress.read_query input) with
        | Error _ -> Ok B.private_json_api_invalid_query
        | Ok query ->
            let* page = Notice_account.with_inbox ~pool:live.pool grant (fun inbox ->
              terminal (N.list inbox N.All ~before:None ~limit:12)) in
            let template = List.mem "delivery.template" (J.query_include_names query) in
            J.query_collection query (List.map (fun item -> item,template) page.items)
            |> Result.map B.private_json_api |> Result.map_error (fun _ -> Reply.Unavailable) in
      Ok (Reply.unchanged_cookies attempt (fun () -> Ok output))) in
  let read_paged_resources admission live service scope attempt input =
    let* decoded = A.Input.recipient_read scope attempt input in
    G.with_reader ~pool:live.pool service scope attempt decoded (fun grant ->
      let* output = match J.Paged.admit admission (Ingress.read_query input) with
        | Error _ -> Ok B.private_json_api_invalid_query
        | Ok request ->
            let* offset = Framework_db.Query.Pagination.request
              ~page:(J.Paged.page request) ~per_page:(J.Paged.per_page request)
              |> Result.map_error (fun _ -> Reply.Unavailable) in
            let* page = terminal (Notice_account.numbered ~pool:live.pool grant offset) in
            let* links = Pagination_links.simple_json_api request page
              |> Result.map_error (fun _ -> Reply.Unavailable) in
            let selection = J.Paged.selection request in
            let template = List.mem "delivery.template" (J.query_include_names selection) in
            J.query_collection ~links selection (List.map (fun item -> item,template) page.items)
            |> Result.map B.private_json_api |> Result.map_error (fun _ -> Reply.Unavailable) in
      Ok (Reply.unchanged_cookies attempt (fun () -> Ok output))) in
  let routes = [bind home_get home pages (fun live service scope attempt input ->
        let* decoded = A.Input.recipient_read scope attempt input in
        G.with_reader ~pool:live.pool service scope attempt decoded (fun grant -> render live attempt grant N.All None));
      bind page_post page pages (fun live service scope attempt input ->
        if Ingress.json_media input then
          let* receipt,(filter,before) = A.Input.recipient_json ~schema:page_criteria scope attempt input in
          G.with_post_reader ~pool:live.pool service scope attempt receipt (fun grant ->
            match V.choice filters filter with
            | Ok filter -> render live attempt grant filter before
            | Error _ ->
                let* document = fixed (Messages.json (messages input) [filter_issue]) in
                Ok (Reply.unchanged_cookies attempt (fun () -> Ok (B.validation_errors document))))
        else
          change ["filter";"before"] (fun live attempt grant fields ->
            let grant = G.read_only grant in
            match V.choice filters (List.assoc "filter" fields) with
            | Error _ -> invalid_filter attempt grant (messages input)
            | Ok filter ->
                let* before = match List.assoc "before" fields with "start" -> Ok None
                  | wire -> Result.map Option.some (lawful (N.id_of_string wire)) in
                render live attempt grant filter before) live service scope attempt input);
      bind mark_post mark [home] (change ["id"] (fun live attempt grant fields ->
        let* id = lawful (N.id_of_string (List.assoc "id" fields)) in
        let* () = Notice_account.with_marker ~pool:live.pool grant (fun marker -> terminal (N.mark_read marker id)) in
        jump attempt));
      bind request_post request [home;status] (fun live service scope attempt input ->
        G.with_form_change ~pool:live.pool ~form:request_form service scope attempt input (send live attempt));
      bind preview_post preview [] (fun live service scope attempt input ->
        G.with_form_feedback ~pool:live.pool ~form:request_form service scope attempt input (fun grant -> function
          | Error fields -> invalid_preview attempt fields
          | Ok value ->
              let* () = check live.publisher grant value in
              detail attempt "Request input is valid."));
      bind status_post status [] (change ["request";"content"] observe);
      bind resources_get resources [] read_resources] in
  match paged_resources with
  | None -> Ok routes
  | Some (destination,(declaration,admission)) ->
      Ok (routes @ [bind declaration destination [] (read_paged_resources admission)])

let routes = routes_for ~pagination:false
let routes_with_pagination = routes_for ~pagination:true
