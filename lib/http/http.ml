open Framework_http_internal
type ('guard,'input) endpoint = ('guard,'input) Framework_http_internal.Contract.endpoint
module Numeric_id = Framework_http_internal.Declaration.Numeric_id
module Slug = Framework_http_internal.Declaration.Slug
type 'guard numeric_endpoint = 'guard Framework_http_internal.Contract.numeric_endpoint
type 'guard slug_endpoint = 'guard Framework_http_internal.Contract.slug_endpoint
type route = Framework_http_internal.Contract.route
type t = Framework_http_internal.Contract.t

let current_trace = Framework_http_internal.Scope.current_trace
let request_logger = Framework_http_internal.Scope.current_logger
type response = Framework_http_internal.Reply.t
type ('input,'output) request_service = ('input,'output) Framework_http_internal.Scope.service
type request_service_error = Framework_http_internal.Scope.service_error = Closed
let call_request = Scope.call_service

type declaration_error = Invalid_declaration | Duplicate_declaration | Too_many_routes
type meth = Get | Head | Post
type access = Public of string | Protected of string
type csrf = Safe_method | Required
type integer_parameter = Framework_http_internal.Declaration.integer_parameter = { minimum : int; maximum : int; default : int }
type numbered_query = Framework_http_internal.Declaration.numbered_query = { page : integer_parameter; per_page : integer_parameter }
type rate_key = Declaration.rate_key = Direct_ipv4 | Verified_account | Verified_tenant
type rate_limit = Declaration.rate_limit = private { policy : string; limit : int; window_seconds : int; key : rate_key }
type manifest_entry = {
  name : string; meth : meth; path : string; access : access; csrf : csrf; numbered_query : numbered_query option; cursor_query : bool; language_preferences : bool; json_api_query : Framework_core.Json_api.query_contract option; path_parameter : string option; slug_parameter : string option; rate_limit : rate_limit option;
}

let error = function
  | Declaration.Invalid_declaration -> Invalid_declaration
  | Duplicate_declaration -> Duplicate_declaration
  | Too_many_routes -> Too_many_routes

let public_get ~name ~path ~reason =
  Declaration.public_get ~name ~path ~reason |> Result.map_error error
  |> Result.map (fun declaration -> Contract.bind declaration ~prepare:(fun _ _ -> Ok ((), ())))

let public_language_get ~name ~path ~reason =
  Declaration.public_language_get ~name ~path ~reason |> Result.map_error error
  |> Result.map (fun declaration ->
    Contract.bind declaration ~prepare:(fun _ request -> Ok ((), Ingress.language_preferences request)))

let public_numeric_get ~name ~prefix ~parameter ~reason =
  Declaration.public_numeric_get ~name ~prefix ~parameter ~reason
  |> Result.map_error error |> Result.map Contract.bind_public_numeric

let numeric_link = Contract.numeric_link
let url_for_numeric_get = Contract.url_for_numeric_get
let route_numeric = Contract.route_numeric

let public_slug_get ~name ~prefix ~parameter ~reason =
  Declaration.public_slug_get ~name ~prefix ~parameter ~reason
  |> Result.map_error error |> Result.map Contract.bind_public_slug

let slug_link = Contract.slug_link
let url_for_slug_get = Contract.url_for_slug_get
let route_slug = Contract.route_slug

type page_input = { page : int; per_page : int }

let paged_prepare (query : numbered_query) =
  let module V = Framework_core.Validation in
  let decimal parameter value =
    if String.starts_with ~prefix:"0" value then Error "expected a positive decimal"
    else V.integer ~min:parameter.minimum ~max:parameter.maximum value in
  let max_bytes = String.length (Printf.sprintf "page=%d&per_page=%d" query.page.maximum query.per_page.maximum) in
  let schema = V.map2 (fun page per_page -> { page = Option.value ~default:query.page.default page;
      per_page = Option.value ~default:query.per_page.default per_page })
      (V.optional "page" (decimal query.page)) (V.optional "per_page" (decimal query.per_page)) in
  let pair field =
    match String.index_opt field '=' with
    | None -> field, ""
    | Some i -> String.sub field 0 i, String.sub field (i + 1) (String.length field - i - 1) in
  fun _ ingress ->
    let target = Ingress.target ingress in
    match String.index_opt target '?' with
    | None -> Ok ((), {page=query.page.default; per_page=query.per_page.default})
    | Some i ->
        let size = String.length target - i - 1 in
        if size = 0 || size > max_bytes then Error Contract.Invalid_input
        else
          let query = String.sub target (i + 1) size in
          let fields = List.map pair (String.split_on_char '&' query) in
          match V.decode schema fields with
          | Ok input -> Ok ((), input)
          | Error _ -> Error Contract.Invalid_input

let public_paged_get ~name ~path ~reason ~default_per_page =
  Declaration.public_paged_get ~name ~path ~reason ~default_per_page |> Result.map_error error
  |> Result.map (fun (declaration, query) -> Contract.bind declaration ~prepare:(paged_prepare query))

let render_page base (query : numbered_query) ~page ~per_page =
  let within (parameter : integer_parameter) value = value >= parameter.minimum && value <= parameter.maximum in
  if within query.page page && within query.per_page per_page
  then Framework_core.Safe_url.with_page base ~page ~per_page
  else Error "page parameters outside the declared bounds"

let page_link endpoint ~page ~per_page =
  match Contract.numbered_query endpoint with
  | Some query -> render_page (Contract.endpoint_url endpoint) query ~page ~per_page
  | None -> Error "page parameters outside the declared bounds"

let url_for_paged_get registry ~name ~page ~per_page =
  Option.bind (Contract.numbered_base registry ~name) (fun (base, query) ->
    Result.to_option (render_page base query ~page ~per_page))

type cursor_input = Framework_core.Cursor_token.t option

let public_cursor_get ~name ~path ~reason =
  let prepare _ ingress =
    let target = Ingress.target ingress in
    match String.index_opt target '?' with
    | None -> Ok ((),None)
    | Some i ->
        let prefix = "?cursor=" in
        let start = i + String.length prefix in
        let size = String.length target - start in
        if size < 1 || size > Framework_core.Cursor_token.max_bytes ||
           String.sub target i (String.length prefix) <> prefix then Error Contract.Invalid_input
        else match Framework_core.Cursor_token.of_string (String.sub target start size) with
          | Ok token -> Ok ((),Some token) | Error _ -> Error Contract.Invalid_input in
  Declaration.public_cursor_get ~name ~path ~reason |> Result.map_error error
  |> Result.map (fun declaration -> Contract.bind declaration ~prepare)

let public_json_api_get ~name ~path ~reason ~resource =
  let module J = Framework_core.Json_api in
  let admit = J.query resource in
  let prepare _ ingress =
    match admit (Ingress.request_query ingress) with
    | Ok selection -> Ok ((), selection)
    | Error _ -> Error Contract.Invalid_json_api_query in
  Declaration.public_json_api_get ~name ~path ~reason ~query:(J.query_contract resource)
  |> Result.map_error error |> Result.map (fun declaration -> Contract.bind declaration ~prepare)

let public_paged_json_api_get ~name ~path ~reason ~default_per_page ~max_per_page ~resource =
  Declaration.public_paged_json_api_get ~name ~path ~reason ~default_per_page ~max_per_page ~resource
  |> Result.map_error error |> Result.map (fun (declaration, admission) ->
    Contract.bind declaration ~prepare:(fun _ ingress ->
      match Framework_core.Json_api.Paged.admit admission (Ingress.request_query ingress) with
      | Ok request -> Ok ((), request)
      | Error _ -> Error Contract.Invalid_json_api_query))

let cursor_link endpoint token =
  Result.get_ok (Framework_core.Safe_url.with_cursor (Contract.endpoint_url endpoint) token)

let url_for_cursor_get registry ~name token =
  Option.bind (Contract.cursor_base registry ~name) (fun base ->
    Result.to_option (Framework_core.Safe_url.with_cursor base token))

module Route_group = struct
  type t = { name_prefix : string; path_prefix : string }

  let group_name name =
    let lower = function 'a'..'z' -> true | _ -> false in
    let segment part =
      part <> "" && lower part.[0] &&
      String.for_all (function '0'..'9' | '_' | '-' -> true | other -> lower other) part in
    String.length name <= 64 && List.for_all segment (String.split_on_char '.' name)

  let target group ~name ~path =
    let module Url = Framework_core.Safe_url in
    let child = Url.to_string path in
    if not (group_name name && Url.is_static_path child) then Error Invalid_declaration else
    let name = group.name_prefix ^ "." ^ name in
    let path = if child = "/" then group.path_prefix else group.path_prefix ^ child in
    if String.length name > 64 || not (Url.is_static_path path) then Error Invalid_declaration
    else Result.map (fun path -> name,path) (Url.of_string path)
         |> Result.map_error (fun _ -> Invalid_declaration)

  let make ?parent ~name ~prefix () =
    let module Url = Framework_core.Safe_url in
    let path = Url.to_string prefix in
    if path = "/" || not (Url.is_static_path path && group_name name) then Error Invalid_declaration
    else match parent with
    | None -> Ok {name_prefix=name;path_prefix=path}
    | Some group ->
        Result.map (fun (name,path) -> {name_prefix=name;path_prefix=Url.to_string path})
          (target group ~name ~path:prefix)

  let declare group ~name ~path constructor =
    Result.bind (target group ~name ~path) (fun (name,path) -> constructor ~name ~path)

  let public_get group ~name ~path ~reason =
    declare group ~name ~path (public_get ~reason)

  let public_language_get group ~name ~path ~reason =
    declare group ~name ~path (public_language_get ~reason)

  let public_numeric_get group ~name ~prefix ~parameter ~reason =
    declare group ~name ~path:prefix (fun ~name ~path ->
      public_numeric_get ~name ~prefix:path ~parameter ~reason)

  let public_slug_get group ~name ~prefix ~parameter ~reason =
    declare group ~name ~path:prefix (fun ~name ~path ->
      public_slug_get ~name ~prefix:path ~parameter ~reason)

  let public_paged_get group ~name ~path ~reason ~default_per_page =
    declare group ~name ~path (public_paged_get ~reason ~default_per_page)

  let public_cursor_get group ~name ~path ~reason =
    declare group ~name ~path (public_cursor_get ~reason)

  let public_json_api_get group ~name ~path ~reason ~resource =
    declare group ~name ~path (public_json_api_get ~reason ~resource)

  let public_paged_json_api_get group ~name ~path ~reason ~default_per_page ~max_per_page ~resource =
    declare group ~name ~path (public_paged_json_api_get ~reason ~default_per_page ~max_per_page ~resource)
end

let route endpoint handler = Contract.route endpoint handler
let create routes = Result.map_error error (Contract.create routes)
let url_for_get = Contract.url_for_get
let url_for_paged_json_api_get = Contract.url_for_paged_json_api_get
let routes registry =
  Contract.entries registry |> List.map (fun (entry : Declaration.entry) ->
    let meth, csrf = match entry.meth with
      | Get -> Get, Safe_method | Head -> Head, Safe_method | Post -> Post, Required in
    let access = match entry.access with Public reason -> Public reason | Protected policy -> Protected policy in
    {name = entry.name; path = entry.path; meth; access; csrf; numbered_query = entry.numbered_query;
     cursor_query = entry.cursor_query; language_preferences = entry.language_preferences; json_api_query = entry.json_api_query; path_parameter = entry.path_parameter; slug_parameter = entry.slug_parameter; rate_limit = entry.rate_limit})
let text ?status body = Reply.text ?status body
let localized_text = Reply.localized_text
let html ?status document = Reply.html ?status document

let json_api document = Reply.json_api document

module Redirect = Reply.Redirect
