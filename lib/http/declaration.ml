type error = Invalid_declaration | Duplicate_declaration | Too_many_routes
type meth = Get | Head | Post
type access = Public of string | Protected of string
type integer_parameter = { minimum : int; maximum : int; default : int }
type numbered_query = { page : integer_parameter; per_page : integer_parameter }
type rate_key = Direct_ipv4 | Verified_account | Verified_tenant
type rate_limit = { policy : string; limit : int; window_seconds : int; key : rate_key }
type entry = { name : string; meth : meth; path : string; access : access; numbered_query : numbered_query option; cursor_query : bool; language_preferences : bool; json_api_query : Framework_core.Json_api.query_contract option; path_parameter : string option; slug_parameter : string option; rate_limit : rate_limit option }
type ('g, 'i) t = {
  entry : entry;
  url : Framework_core.Safe_url.t;
  json_api_page : (page:int -> per_page:int -> Framework_core.Safe_url.t option) option;
}

let lower c = c >= 'a' && c <= 'z'
let digit c = c >= '0' && c <= '9'
let identifier s =
  String.length s > 0 && String.length s <= 64 && lower s.[0] &&
  String.for_all (fun c -> lower c || digit c || c = '_' || c = '.' || c = '-') s

let valid_path = Framework_core.Safe_url.is_static_path

let make ?numbered_query ?json_api_query ?(cursor_query=false) ?(language_preferences=false) ~meth ~name ~path access =
  let canonical = Framework_core.Safe_url.to_string path in
  if identifier name && valid_path canonical then Ok { entry = { name; meth; path = canonical; access; numbered_query; cursor_query; language_preferences; json_api_query; path_parameter = None; slug_parameter = None; rate_limit = None }; url = path; json_api_page = None }
  else Error Invalid_declaration

let public ?json_api_query ?(cursor_query=false) ?(language_preferences=false) ?(meth=Get) ~name ~path ~reason numbered_query =
  if String.length reason <= 128 && String.exists ((<>) ' ') reason &&
     String.for_all (fun c -> c >= ' ' && c <= '~') reason
  then make ?numbered_query ?json_api_query ~cursor_query ~language_preferences ~meth ~name ~path (Public reason)
  else Error Invalid_declaration

let browser_public_get ~name ~path ~reason = public ~name ~path ~reason None
let public_get = browser_public_get
let rate_limit_with_key key ~name ~limit ~window_seconds =
  if identifier name && String.length name <= 48 && limit >= 1 && limit <= 1_000_000 &&
     window_seconds >= 1 && window_seconds <= 3600
  then Ok {policy=name;limit;window_seconds;key} else Error Invalid_declaration

let rate_limit = rate_limit_with_key Direct_ipv4
let account_rate_limit = rate_limit_with_key Verified_account
let tenant_rate_limit = rate_limit_with_key Verified_tenant

let public_rate_limited_get ~policy ~name ~path ~reason =
  if policy.key <> Direct_ipv4 then Error Invalid_declaration else
  Result.map (fun declaration -> {declaration with entry = {declaration.entry with rate_limit=Some policy}})
    (public_get ~name ~path ~reason)

let public_language_get ~name ~path ~reason = public ~language_preferences:true ~name ~path ~reason None
let public_head ~name ~path ~reason = public ~meth:Head ~name ~path ~reason None
let asset ~head ~name ~path ~reason =
  public ~meth:(if head then Head else Get) ~name ~path ~reason None
let public_cursor_get ~name ~path ~reason = public ~cursor_query:true ~name ~path ~reason None

let public_json_api_get ~name ~path ~reason ~query = public ~json_api_query:query ~name ~path ~reason None

let paged_json_api ~path ~default_per_page ~max_per_page resource declare =
  let module J = Framework_core.Json_api in
  match J.Paged.make ~path ~default_per_page ~max_per_page resource with
  | Error _ -> Error Invalid_declaration
  | Ok admission ->
      let bounds = J.Paged.bounds admission in
      let numbered = { page = {minimum=1;maximum=bounds.maximum_page;default=1};
                       per_page = {minimum=1;maximum=bounds.maximum_size;default=bounds.default_size} } in
      let link ~page ~per_page = Result.to_option (J.Paged.initial_link admission ~page ~per_page) in
      Result.map (fun declaration -> { declaration with json_api_page = Some link }, admission)
        (declare numbered (J.query_contract resource))

let public_paged_json_api_get ~name ~path ~reason ~default_per_page ~max_per_page ~resource =
  paged_json_api ~path ~default_per_page ~max_per_page resource
    (fun numbered query -> public ~json_api_query:query ~name ~path ~reason (Some numbered))

let public_paged_get ~name ~path ~reason ~default_per_page =
  let query = { page = {minimum=1; maximum=10_000; default=1};
                per_page = {minimum=1; maximum=100; default=default_per_page} } in
  if default_per_page < query.per_page.minimum || default_per_page > query.per_page.maximum then Error Invalid_declaration
  else Result.map (fun declaration -> declaration, query) (public ~name ~path ~reason (Some query))

let protected_method ~meth ~name ~path ~policy =
  if identifier policy then make ~meth ~name ~path (Protected policy)
  else Error Invalid_declaration

let protected_read ~meth ~name ~path ~policy =
  match meth with
  | Get | Head -> protected_method ~meth ~name ~path ~policy
  | Post -> Error Invalid_declaration

let protected_account_rate_limited_get ~limit ~name ~path ~policy =
  if limit.key <> Verified_account then Error Invalid_declaration else
  Result.map (fun declaration -> {declaration with entry = {declaration.entry with rate_limit=Some limit}})
    (protected_read ~meth:Get ~name ~path ~policy)

let protected_post ~name ~path ~policy = protected_method ~meth:Post ~name ~path ~policy

let protected_json_api_get ~name ~path ~policy ~query =
  if identifier policy then make ~json_api_query:query ~meth:Get ~name ~path (Protected policy)
  else Error Invalid_declaration

let protected_paged_json_api_get ~name ~path ~policy ~default_per_page ~max_per_page ~resource =
  if not (identifier policy) then Error Invalid_declaration
  else paged_json_api ~path ~default_per_page ~max_per_page resource
    (fun numbered_query json_api_query ->
      make ~numbered_query ~json_api_query ~meth:Get ~name ~path (Protected policy))

let entry declaration = declaration.entry
let url declaration = declaration.url
let json_api_page_link declaration ~page ~per_page =
  Option.bind declaration.json_api_page (fun link -> link ~page ~per_page)

module Numeric_id = struct
  type t = int64
  let of_int64 value = if value > 0L then Some value else None
  let to_int64 value = value
  let max_bytes = 19

  let parse digits =
    let length = String.length digits in
    if length = 0 || length > max_bytes || digits.[0] = '0' || not (String.for_all digit digits)
    then None
    else Option.bind (Int64.of_string_opt digits) of_int64
end

module Slug = struct
  type t = string
  let max_bytes = 64
  let to_string value = value

  let of_string value =
    let length = String.length value in
    let alphanumeric c = lower c || digit c in
    let rec canonical index after_hyphen =
      if index = length then not after_hyphen
      else if alphanumeric value.[index] then canonical (index + 1) false
      else if value.[index] = '-' && not after_hyphen then canonical (index + 1) true
      else false in
    if length > 0 && length <= max_bytes && canonical 0 true then Some value else None
end

type public_access
type protected_access
type _ segment = Numeric : Numeric_id.t segment | Slug : Slug.t segment
type ('access,'guard,'value) terminal = {
  terminal_entry : entry;
  prefix : string;
  segment : 'value segment;
}
type ('access,'guard) numeric = ('access,'guard,Numeric_id.t) terminal
type ('access,'guard) slug = ('access,'guard,Slug.t) terminal

let join prefix segment = if prefix = "/" then "/" ^ segment else prefix ^ "/" ^ segment

let max_bytes : type value. value segment -> int = function
  | Numeric -> Numeric_id.max_bytes
  | Slug -> Slug.max_bytes

let terminal : type value. value segment -> ('g,'i) t -> parameter:string ->
  (('a,'g,value) terminal,error) result = fun segment declaration ~parameter ->
  let prefix = declaration.entry.path in
  let length = String.length parameter in
  if String.length (join prefix (String.make (max_bytes segment) '1')) > 256 ||
     length = 0 || length > 32 || not (lower parameter.[0]) ||
     not (String.for_all (fun c -> lower c || digit c || c = '_') parameter)
  then Error Invalid_declaration
  else
    let numeric,slug = match segment with
      | Numeric -> Some parameter,None
      | Slug -> None,Some parameter in
    Ok {prefix; segment; terminal_entry = {declaration.entry with
      path = join prefix ("{" ^ parameter ^ "}"); path_parameter = numeric; slug_parameter = slug}}

let public_numeric_get ~name ~prefix ~parameter ~reason =
  Result.bind (public_get ~name ~path:prefix ~reason) (terminal Numeric ~parameter)

let protected_numeric_get ~name ~prefix ~parameter ~policy =
  Result.bind (protected_method ~meth:Get ~name ~path:prefix ~policy) (terminal Numeric ~parameter)

let protected_tenant_rate_limited_numeric_get ~limit ~name ~prefix ~parameter ~policy =
  if limit.key <> Verified_tenant then Error Invalid_declaration
  else Result.map (fun route ->
    {route with terminal_entry = {route.terminal_entry with rate_limit=Some limit}})
    (protected_numeric_get ~name ~prefix ~parameter ~policy)

let public_slug_get ~name ~prefix ~parameter ~reason =
  Result.bind (public_get ~name ~path:prefix ~reason) (terminal Slug ~parameter)

let protected_slug_get ~name ~prefix ~parameter ~policy =
  Result.bind (protected_method ~meth:Get ~name ~path:prefix ~policy) (terminal Slug ~parameter)

let terminal_entry route = route.terminal_entry
let terminal_prefix route = route.prefix
let terminal_segment route = route.segment
let terminal_url : type value. ('a,'g,value) terminal -> value -> Framework_core.Safe_url.t =
  fun route value ->
    let segment = match route.segment with
      | Numeric -> Int64.to_string (Numeric_id.to_int64 value)
      | Slug -> Slug.to_string value in
    Result.get_ok (Framework_core.Safe_url.of_string (join route.prefix segment))

let terminal_parts target =
  if String.length target > 256 then None else
  match String.rindex_opt target '/' with
  | None -> None
  | Some offset ->
      let length = String.length target - offset - 1 in
      if length = 0 || length > Slug.max_bytes then None
      else Some (String.sub target 0 (max offset 1), String.sub target (offset + 1) length)

let terminal_parse : type value. ('a,'g,value) terminal -> string -> value option =
  fun route value ->
    match route.segment with Numeric -> Numeric_id.parse value | Slug -> Slug.of_string value

let terminal_value route target =
  match terminal_parts target with
  | Some (prefix,value) when prefix = route.prefix -> terminal_parse route value
  | _ -> None

type browser_role = Login_post | Edit_post | Action_post | Redirect_get
type browser_destination = Destination of browser_role * string * string

let browser_destination ~role ~name ~path =
  let path = Framework_core.Safe_url.to_string path in
  if identifier name && valid_path path then Ok (Destination (role, name, path))
  else Error Invalid_declaration

let browser_role (Destination (role, _, _)) = role
let browser_name (Destination (_, name, _)) = name
let browser_path (Destination (_, _, path)) =
  (* Narrowing to a form action or Location revalidates the canonical spelling. *)
  if valid_path path then path else invalid_arg "invalid browser destination"
