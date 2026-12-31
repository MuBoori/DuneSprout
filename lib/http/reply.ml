module Assets = Framework_view.Asset_manifest
module View = Framework_view.View
type asset_snapshot = { file : Assets.asset; bytes : string; tag : string }
type content = Text of string | Html of View.document * bool
             | Json_api of Framework_core.Json_api.document | Json_api_bad_query
             | Internal_failure of Http_error.representation * Framework_core.Trace_id.t option
             | Asset of asset_snapshot | Redirect_path of string | Public_rate_limited of int
type plain = { status : int; content : content; allow : string option; owner : Scope.t option; vary_accept : bool; language : string option }
type selector = unit ref
type t = Plain of plain | Classified of Scope.t * selector
type connection = Close | Reuse
type wire = { head : string; body : string; connection : connection }
type emergency = Bad_request | Incomplete | Too_large | Expectation_failed
               | Too_many_headers | Unsupported_version | Timeout | Internal_error

let make status content =
  if status < 200 || status > 599 then invalid_arg "invalid response status";
  { status; content; allow = None; owner = None; vary_accept = false; language = None }

let text ?(status = 200) body = Plain (make status (Text body))
let internal_failure ~media ~trace = Plain (make 500 (Internal_failure (media,trace)))
let localized_text rendered =
  let module T = Framework_core.Translation in
  Plain { (make 200 (Text (T.text rendered))) with language = Some (T.language rendered) }

let html ?(status = 200) document = Plain (make status (Html (document, false)))
module Redirect = struct
  type status = Moved_permanently | Found | See_other | Temporary_redirect | Permanent_redirect

  let to_local ?(status=Found) target =
    let path = Framework_core.Safe_url.to_string target in
    if not (Framework_core.Safe_url.is_static_path path) then None
    else
      let code = match status with
        | Moved_permanently -> 301 | Found -> 302 | See_other -> 303
        | Temporary_redirect -> 307 | Permanent_redirect -> 308 in
      Some (Plain (make code (Redirect_path path)))
end

let frontend_page document = Plain (make 200 (Html (document, true)))
let signed_response = function
  | Plain { content = (Text _ | Json_api _ | Json_api_bad_query); _ } as reply -> reply
  | Plain { content = Html (doc,false); _ } as reply when not (View.allows_modules doc) -> reply
  | _ -> text ~status:500 "Internal server error"
let vary_accept = function
  | Plain plain -> Plain {plain with vary_accept=true}
  | Classified _ -> raise Scope.Invalid_scope
let unacceptable () = { (make 406 (Text "Not acceptable")) with vary_accept=true }
let not_acceptable = Plain (unacceptable ())
let accept_header = "vary: Accept\r\n"

let json_api document = Plain (make 200 (Json_api document))
let invalid_json_api_query = Plain (make 400 Json_api_bad_query)
let json_api_bad_query_body = {|{"errors":[{"status":"400","code":"invalid_query","title":"Invalid JSON:API query"}]}|}
let asset_snapshot ~tag file bytes =
  if String.length tag <> 64 ||
     not (String.for_all (function '0'..'9' | 'a'..'f' -> true | _ -> false) tag)
  then invalid_arg "invalid asset tag";
  { file; bytes; tag }
let asset ~not_modified snapshot = Plain (make (if not_modified then 304 else 200) (Asset snapshot))

let method_not_allowed methods =
  let allow = List.filter_map (fun (meth, label) ->
    if List.mem meth methods then Some label else None) [Declaration.Get, "GET"; Declaration.Head, "HEAD"; Declaration.Post, "POST"] in
  Plain { (make 405 (Text "Method not allowed")) with allow = Some (String.concat ", " allow) }

let scope_response scope (reply : t) =
  Scope.check_handling scope;
  match reply with
  | Plain ({ owner = None; _ } as p) -> Plain { p with owner = Some scope }
  | Plain { owner = Some _; _ } | Classified _ -> raise Scope.Invalid_scope

let make_security_headers ~same_origin ~modules ~connect =
  let script = if modules then "; script-src 'self'; worker-src 'none'" else "" in
  let connect = if modules && connect then "; connect-src 'self'" else "" in
  "content-security-policy: default-src 'none'; base-uri 'none'; frame-ancestors 'none'; form-action 'self'; style-src 'self'" ^ script ^ connect ^ "\r\n" ^
  "x-content-type-options: nosniff\r\nx-frame-options: DENY\r\n" ^
  (if same_origin then "referrer-policy: same-origin\r\n" else "referrer-policy: no-referrer\r\n")

let default_headers = make_security_headers ~same_origin:false ~modules:false ~connect:false
let form_headers = make_security_headers ~same_origin:true ~modules:false ~connect:false
let module_headers = make_security_headers ~same_origin:false ~modules:true ~connect:false

let frontend_headers = make_security_headers ~same_origin:false ~modules:true ~connect:true

let no_store = "cache-control: no-store\r\n"
let close_header = "connection: close\r\n"

let default_ok_prefix connection_header =
  "HTTP/1.1 " ^ Cohttp.Code.string_of_status (Cohttp.Code.status_of_code 200) ^ "\r\n"
  ^ connection_header ^ default_headers ^ no_store

let close_ok_prefix = default_ok_prefix close_header
let reuse_ok_prefix = default_ok_prefix ""

let frame_head ~connection ~head_only ~status ~same_origin ~modules ~connect ~cache ~content_type ~length ~extra =
  let connection = match connection with
    | Reuse when head_only || status = 204 || status = 304 || Option.is_some length -> Reuse
    | Close | Reuse -> Close in
  let suffix = [extra; "\r\n"] in
  let suffix = match length with
    | None -> suffix
    | Some bytes -> "content-length: " :: string_of_int bytes :: "\r\n" :: suffix in
  let suffix = match content_type with
    | None -> suffix
    | Some value -> "content-type: " :: value :: "\r\n" :: suffix in
  let head =
    if status = 200 && not same_origin && not modules && cache = no_store then
      let prefix = match connection with Close -> close_ok_prefix | Reuse -> reuse_ok_prefix in
      String.concat "" (prefix :: suffix)
    else
      let headers =
        if same_origin then form_headers
        else if modules then (if connect then frontend_headers else module_headers)
        else default_headers in
      let connection_header = match connection with Close -> close_header | Reuse -> "" in
      let status = Cohttp.Code.string_of_status (Cohttp.Code.status_of_code status) in
      String.concat "" ("HTTP/1.1 " :: status :: "\r\n" :: connection_header :: headers :: cache :: suffix) in
  head,connection

let browser_wire_limit = 262_144

let internal_failure_body ~suppressed media trace =
  let open Http_error in
  let content_type = match media with
    | Plain -> "text/plain; charset=utf-8"
    | Html -> "text/html; charset=utf-8"
    | Json -> "application/json"
    | Problem_json -> "application/problem+json" in
  let json prefix =
    (* The opaque trace is canonical ASCII hexadecimal. *)
    match trace with
    | None -> prefix ^ "}"
    | Some id -> prefix ^ ",\"trace_id\":\"" ^ Framework_core.Trace_id.to_string id ^ "\"}" in
  let body = if suppressed then "" else match media with
    | Plain -> "Internal server error"
    | Html ->
        let title = "Internal server error" in
        let reference = match trace with
          | None -> []
          | Some id -> [View.p [View.text "Request reference "; View.text (Framework_core.Trace_id.to_string id)]] in
        View.render (View.page ~title (View.h1 [View.text title] :: reference))
    | Json -> json {|{"code":"internal_error","message":"Internal server error"|}
    | Problem_json -> json {|{"type":"about:blank","title":"Internal Server Error","status":500,"code":"internal_error"|} in
  true,content_type,false,body

let rec render ?(connection=Close) ?retry ~head_only reply =
  let exception Output_limit in
  try
    let suppressed = head_only || List.mem reply.status [204; 205; 304] in
    let bounded, content_type, modules, body = match reply.content with
      | Redirect_path _ -> true, "text/plain; charset=utf-8", false, ""
      | Text s -> false, "text/plain; charset=utf-8", false, (if suppressed then "" else s)
      | Public_rate_limited _ ->
          true, "text/plain; charset=utf-8", false, (if suppressed then "" else "Too many requests")
      | Html (doc, _) ->
          let bounded = View.contains_rich_text doc in
          let body =
            if suppressed then ""
            else if bounded then (
              match View.render_bounded ~max_bytes:browser_wire_limit doc with
              | Some body -> body
              | None -> raise Output_limit)
            else View.render doc in
          bounded, "text/html; charset=utf-8", View.allows_modules doc, body
      | Json_api doc -> true, "application/vnd.api+json", false,
          (if suppressed then "" else Framework_core.Json_api.body doc)
      | Json_api_bad_query -> true, "application/vnd.api+json", false,
          (if suppressed then "" else json_api_bad_query_body)
      | Internal_failure (media,trace) -> internal_failure_body ~suppressed media trace
      | Asset snapshot ->
          false, Assets.media_type snapshot.file, false, (if suppressed then "" else snapshot.bytes) in
    let length = match reply.content with
      | Redirect_path _ -> Some 0
      | Asset _ when reply.status = 304 -> None
      | Asset snapshot -> Some (String.length snapshot.bytes)
      | Json_api doc -> Some (String.length (Framework_core.Json_api.body doc))
      | Json_api_bad_query -> Some (String.length json_api_bad_query_body)
      | Public_rate_limited _ -> Some (String.length "Too many requests")
      | Text _ | Html _ | Internal_failure _ when head_only || reply.status = 204 || reply.status = 304 -> None
      | Text _ | Html _ | Internal_failure _ -> Some (String.length body) in
    let extra = match reply.allow with None -> "" | Some s -> "allow: " ^ s ^ "\r\n" in
    let extra = match reply.content with
      | Redirect_path path -> "location: " ^ path ^ "\r\n" ^ extra
      | Internal_failure (_,Some id) -> "x-request-id: " ^ Framework_core.Trace_id.to_string id ^ "\r\n" ^ extra
      | _ -> extra in
    let extra = match reply.language with
      | None -> extra
      | Some tag -> "content-language: " ^ tag ^ "\r\nvary: Accept-Language\r\n" ^ extra in
    let extra = if reply.vary_accept then accept_header ^ extra else extra in
    let retry = match reply.content with Public_rate_limited seconds -> Some seconds | _ -> retry in
    let extra = match retry with None -> extra | Some seconds -> Printf.sprintf "retry-after: %d\r\n" seconds ^ extra in
    let connect = match reply.content with Html (_, true) -> true | _ -> false in
    let cache, content_type = match reply.content with
      | Asset snapshot ->
          "cache-control: public, no-cache\r\netag: \"" ^ snapshot.tag ^ "\"\r\n",
          (if reply.status = 304 then None else Some content_type)
      | _ -> no_store, Some content_type in
    let head,connection = frame_head ~connection ~head_only ~status:reply.status ~same_origin:false
      ~modules ~connect ~cache ~content_type ~length ~extra in
    if bounded && String.length head > browser_wire_limit - String.length body then raise Output_limit;
    {head; body; connection}
  with Output_limit -> render ~head_only (make 500 (Text "Internal server error"))

let emergency ~head_only error =
  let status, message = match error with
    | Bad_request -> 400, "Invalid HTTP request"
    | Incomplete -> 400, "Incomplete HTTP request"
    | Too_large -> 413, "Request body too large"
    | Expectation_failed -> 417, "Expect is not supported"
    | Too_many_headers -> 431, "Headers too large"
    | Unsupported_version -> 505, "HTTP/1.1 required"
    | Timeout -> 408, "Request timeout"
    | Internal_error -> 500, "Internal server error" in
  render ~head_only (make status (Text message))

module Browser_output = struct
  module Form = Framework_view.View.Form
  type profile = Browser_origin.profile = Loopback | Protected
  type layout = { title : string; introduction : string }
  type projection = string
  type login_action = Login_action of string
  type edit_action = Edit_action of string
  type action_destination = Action_destination of string
  type clean_target = Clean_target of string
  type read_document = Detail of layout * projection
    | Form_feedback of layout * (string * string) list * clean_target * string
  type action = { destination : action_destination; form : Form.t }
  type form_document = Actions of layout * string list * action list | Login of layout * login_action | Edit of layout * edit_action * projection
                   | Action of layout * action_destination | Recovery_request of layout * action_destination
                   | Recovery_redeem of layout * action_destination
                   | Recent_password of layout * action_destination
  type session_value = Session of string
  type csrf_value = Csrf of string
  type pair = { session : session_value; csrf : csrf_value }
  type form_result = Ready | Validation_failed | Revision_conflict
  type cookies = Unchanged | Issue of pair | Clear
  type t =
    | Private_read of read_document
    | Private_json_api of (Framework_core.Json_api.document, unit) result
    | Validation_errors of Framework_core.Validation_messages.document
    | Clean_form of form_result * form_document * csrf_value
    | New_session_form of form_document * pair
    | Redirect of clean_target * cookies

  let valid_text ~multiline s =
    String.is_valid_utf_8 s &&
    String.for_all (fun c ->
      (c >= ' ' && c <> '\127') || (multiline && (c = '\n' || c = '\t'))) s

  let layout ~title ~introduction =
    if String.length title <= 160 && String.length introduction <= 512
       && valid_text ~multiline:false title && valid_text ~multiline:false introduction
    then Some { title; introduction } else None

  let projection s =
    if String.length s <= 65536 && valid_text ~multiline:true s then Some s else None

  let narrow role wrap d =
    if Declaration.browser_role d = role then Some (wrap (Declaration.browser_path d)) else None

  let login_action = narrow Declaration.Login_post (fun path -> Login_action path)
  let edit_action = narrow Declaration.Edit_post (fun path -> Edit_action path)
  let action_destination = narrow Declaration.Action_post (fun path -> Action_destination path)
  let action ~label ~destination ~fields =
    let rec controls = function
      | [] -> Some []
      | (name,value) :: rest ->
          Option.bind (Form.hidden ~name ~value) (fun field ->
            Option.map (List.cons field) (controls rest)) in
    if List.compare_length_with fields 3 > 0 then None
    else Option.bind (controls fields) (fun fields ->
      Option.map (fun form -> {destination; form}) (Form.make ~submit:label fields))

  let named_action ~destinations ~name form =
    match List.filter (fun destination -> Declaration.browser_name destination = name) destinations with
    | [destination] -> Option.map (fun destination -> {destination; form}) (action_destination destination)
    | [] | _ :: _ :: _ -> None

  let max_actions = 64

  let actions_form layout ~paragraphs actions =
    if List.compare_length_with paragraphs 16 <= 0 && List.compare_length_with actions max_actions <= 0 &&
       List.for_all (fun text -> String.length text <= 160 && valid_text ~multiline:false text) paragraphs
    then Some (Actions (layout,paragraphs,actions)) else None

  let has_validation_errors = function
    | Actions (_, _, actions) -> List.exists (fun action -> Form.has_errors action.form) actions
    | Login _ | Edit _ | Action _ | Recovery_request _ | Recovery_redeem _ | Recent_password _ -> false

  let action_form layout action = Action (layout, action)
  let clean_target = narrow Declaration.Redirect_get (fun path -> Clean_target path)
  let private_detail layout value = Detail (layout, value)
  let private_form_feedback layout ~issues ~return_to ~return_label =
    let short_text text = String.length text > 0 && String.length text <= 160 &&
      valid_text ~multiline:false text in
    if issues <> [] && List.compare_length_with issues 3 <= 0 &&
       List.for_all (fun (label, message) -> short_text label && short_text message) issues &&
       short_text return_label then Some (Form_feedback (layout, issues, return_to, return_label))
    else None
  let login_form layout action = Login (layout, action)
  let recovery_request_form layout action = Recovery_request (layout, action)
  let recovery_redeem_form layout action = Recovery_redeem (layout, action)
  let recent_password_form layout action = Recent_password (layout, action)
  let edit_form layout action value = Edit (layout, action, value)

  let canonical_token s =
    (* 32 bytes leave four data bits in the last sextet, then two zero bits. *)
    String.length s = 43 && String.contains "AEIMQUYcgkosw048" s.[42] &&
    String.for_all (function
      | 'A' .. 'Z' | 'a' .. 'z' | '0' .. '9' | '-' | '_' -> true
      | _ -> false) s

  let session_value s = if canonical_token s then Some (Session s) else None
  let csrf_value s = if canonical_token s then Some (Csrf s) else None
  let pair session csrf = { session; csrf }
  let private_read doc = Private_read doc
  let private_json_api doc = Private_json_api (Ok doc)
  let private_json_api_invalid_query = Private_json_api (Error ())
  let validation_errors doc = Validation_errors doc
  let clean_form result doc csrf = Clean_form (result, doc, csrf)
  let new_session_form doc pair = New_session_form (doc, pair)
  let clean_redirect target = Redirect (target, Unchanged)
  let issued_redirect target pair = Redirect (target, Issue pair)
  let cleared_redirect target = Redirect (target, Clear)
end

(* The only variable HTML text is escaped. Literal pieces contain fixed markup,
   canonical unreserved paths, or canonical base64url field values. *)
type html_piece = Literal of string | Escaped of string

let page (layout : Browser_output.layout) contents =
  [Literal "<!doctype html><html><head><meta charset=\"utf-8\"><title>";
   Escaped layout.title; Literal "</title></head><body><p>"; Escaped layout.introduction;
   Literal "</p>"] @ contents @ [Literal "</body></html>"]

let form_body result doc (Browser_output.Csrf csrf) =
  let open Browser_output in
  let status, message = match result with
    | Ready -> 200, ""
    | Validation_failed -> 422, "<p>Validation failed</p>"
    | Revision_conflict -> 409, "<p>Revision conflict</p>" in
  let form ?(multipart=false) action fields button =
    let encoding = if multipart then [Literal " enctype=\"multipart/form-data\""] else [] in
    [Literal "<form method=\"post\" action=\""; Literal action; Literal "\""] @ encoding @
    [Literal "><input type=\"hidden\" name=\"_token\" value=\""; Literal csrf; Literal "\">"]
    @ fields @ [Literal "<button type=\"submit\">"; Escaped button; Literal "</button></form>"] in
  let single layout action fields = status, page layout (Literal message :: form action fields "Submit") in
  match doc with
  | Actions (layout,paragraphs,actions) ->
      let paragraph text = [Literal "<p>"; Escaped text; Literal "</p>"] in
      let name_attribute name = [Literal " name=\""; Escaped name; Literal "\""] in
      let value_attribute value = [Literal " value=\""; Escaped value; Literal "\""] in
      let invalid_attribute = function
        | None -> [] | Some _ -> [Literal " aria-invalid=\"true\""] in
      let visible label error control =
        let message = match error with None -> [] | Some error ->
          [Literal "<p role=\"alert\">"; Escaped error; Literal "</p>"] in
        [Literal "<label>"; Escaped label] @ control @ [Literal "</label>"] @ message in
      let field = function
        | Form.Hidden {name;value} ->
            [Literal "<input type=\"hidden\""] @ name_attribute name @ value_attribute value @ [Literal ">"]
        | Form.Text c ->
            visible c.label c.error ([Literal "<input type=\"text\""] @ name_attribute c.name @ value_attribute c.value
              @ invalid_attribute c.error @ [Literal ">"])
        | Form.Textarea c ->
            visible c.label c.error ([Literal "<textarea"] @ name_attribute c.name @ invalid_attribute c.error
              @ [Literal ">\n"; Escaped c.value; Literal "</textarea>"]) in
      let checkbox (Form.Checkbox (c, selected)) =
        let checked = if selected then [Literal " checked"] else [] in
        visible c.label c.error ([Literal "<input type=\"checkbox\""] @ name_attribute c.name @
          value_attribute c.value @ checked @ invalid_attribute c.error @ [Literal ">"]) in
      let action {destination=Action_destination path;form=fields} =
        match Form.file fields with
        | None ->
            let controls = List.concat_map field (Form.fields fields) @
              List.concat_map checkbox (Form.checkboxes fields) in
            form path controls (Form.submit fields)
        | Some (Form.File {policy;label;error}) ->
            let module M = Framework_core.Multipart in
            let controls = visible label error
                ([Literal "<input type=\"file\""] @ name_attribute (M.field policy) @
                 [Literal " accept=\""; Escaped (M.accept policy); Literal "\" required"] @
                 invalid_attribute error @ [Literal ">"]) in
            form ~multipart:true path controls (Form.submit fields) in
      status, page layout (Literal message :: (List.concat_map paragraph paragraphs @ List.concat_map action actions))
  | Login (layout, Login_action action) ->
      single layout action [Literal ("<label>Email<input type=\"email\" name=\"email\"></label>" ^
                                    "<label>Password<input type=\"password\" name=\"password\"></label>")]
  | Recovery_request (layout, Action_destination action) ->
      single layout action [Literal "<label>Email<input type=\"email\" name=\"email\" autocomplete=\"email\"></label>"]
  | Recent_password (layout, Action_destination action) ->
      single layout action [Literal "<label>Password<input type=\"password\" name=\"password\" autocomplete=\"current-password\"></label>"]
  | Recovery_redeem (layout, Action_destination action) ->
      single layout action [Literal "<label>Code<input type=\"password\" name=\"code\" autocomplete=\"one-time-code\"></label>";
        Literal "<label>New password<input type=\"password\" name=\"password\" autocomplete=\"new-password\"></label>";
        Literal "<label>Confirm password<input type=\"password\" name=\"confirm\" autocomplete=\"new-password\"></label>"]
  | Action (layout, Action_destination action) -> single layout action []
  | Edit (layout, Edit_action action, value) ->
      (* HTML consumes the first newline immediately following a textarea start tag. *)
      single layout action [Literal "<label>Body<textarea name=\"body\">\n"; Escaped value; Literal "</textarea></label>"]

let cookie_fields profile cookies =
  let open Browser_output in
  let session_name, csrf_name = Browser_origin.cookie_names profile in
  let attrs = match profile with
    | Loopback -> "; HttpOnly; Path=/; SameSite=Lax"
    | Protected -> "; Secure; HttpOnly; Path=/; SameSite=Lax" in
  let fields session csrf suffix =
    let field name value = "set-cookie: " ^ name ^ "=" ^ value ^ attrs ^ suffix ^ "\r\n" in
    field session_name session ^ field csrf_name csrf in
  match cookies with
  | Unchanged -> ""
  | Issue { session = Session s; csrf = Csrf c } -> fields s c ""
  | Clear -> fields "" "" "; Max-Age=0"

let html_entity = function
  | '&' -> Some "&amp;" | '<' -> Some "&lt;" | '>' -> Some "&gt;"
  | '"' -> Some "&quot;" | '\'' -> Some "&#39;" | _ -> None

let bounded_browser_wire ~connection ~status ~same_origin ~content_type ~extra pieces =
  let exception Too_large in
  let size = ref 0 in
  let count n =
    if n > browser_wire_limit - !size then raise Too_large;
    size := !size + n in
  try
    List.iter (function
      | Literal s -> count (String.length s)
      | Escaped s -> String.iter (fun c -> match html_entity c with
          | None -> count 1 | Some entity -> count (String.length entity)) s) pieces;
    let body_size = !size in
    let head,connection = frame_head ~connection ~head_only:false ~status ~same_origin
      ~modules:false ~connect:false ~cache:no_store ~content_type:(Some (content_type ^ "; charset=utf-8"))
      ~length:(Some body_size) ~extra in
    count (String.length head);
    let buf = Buffer.create body_size in
    List.iter (function
      | Literal s -> Buffer.add_string buf s
      | Escaped s -> String.iter (fun c -> match html_entity c with
          | None -> Buffer.add_char buf c | Some entity -> Buffer.add_string buf entity) s) pieces;
    Some { head; body = Buffer.contents buf; connection }
  with Too_large -> None

(* Private entry point for the classified reply writer. *)
let _render_browser ~profile ?(connection=Close) ?(vary_accept=false) output =
  let open Browser_output in
  let html ~status ~same_origin cookies =
    bounded_browser_wire ~connection ~status ~same_origin ~content_type:"text/html"
      ~extra:(cookie_fields profile cookies) in
  let json ~status ~extra body =
    let length = String.length body in
    let head,connection = frame_head ~connection ~head_only:false ~status ~same_origin:false
      ~modules:false ~connect:false ~cache:no_store
      ~content_type:(Some "application/vnd.api+json") ~length:(Some length) ~extra in
    if String.length head > browser_wire_limit - length then None else Some {head; body; connection} in
  match output with
  | Private_read (Detail (layout, value)) ->
      html ~status:200 ~same_origin:false Unchanged (page layout
        [Literal "<p>"; Escaped value; Literal "</p>"])
  | Private_read (Form_feedback (layout, issues, Clean_target target, label)) ->
      let items = List.concat_map (fun (field, message) ->
        [Literal "<li><strong>"; Escaped field; Literal "</strong> "; Escaped message;
         Literal "</li>"]) issues in
      html ~status:422 ~same_origin:false Unchanged (page layout
        ([Literal "<h1>Request needs correction</h1><ul>"] @ items @
         [Literal "</ul><p><a href=\""; Escaped target; Literal "\">"; Escaped label; Literal "</a></p>"]))
  | Private_json_api result ->
      let status, body = match result with
        | Ok document -> 200, Framework_core.Json_api.body document
        | Error () -> 400, json_api_bad_query_body in
      json ~status ~extra:(if vary_accept then accept_header else "") body
  | Validation_errors document ->
      let module Messages = Framework_core.Validation_messages in
      let extra = "content-language: " ^ Messages.language document ^ "\r\nvary: Accept-Language\r\n" in
      json ~status:422 ~extra (Messages.body document)
  | Clean_form (result, doc, csrf) ->
      let status, body = form_body result doc csrf in
      html ~status ~same_origin:true Unchanged body
  | New_session_form (doc, pair) ->
      let status, body = form_body Ready doc pair.csrf in
      html ~status ~same_origin:false (Issue pair) body
  | Redirect (Clean_target path, cookies) ->
      let extra = "location: " ^ path ^ "\r\n" ^ cookie_fields profile cookies in
      bounded_browser_wire ~connection ~status:303 ~same_origin:false ~content_type:"text/plain" ~extra []

type retry_after = int
let retry_after seconds = if seconds >= 1 && seconds <= 2678400 then Some seconds else None
let rate_limited retry_after = Plain (make 429 (Public_rate_limited retry_after))
type terminal_denial = Denied | Missing | Conflict | Invalid_input | Body_too_large | Not_acceptable
                     | Rate_limited of retry_after | Unavailable
type browser_failure = Delivery_unavailable
type browser_renderer = unit -> (Browser_output.t, browser_failure) result
type cookie_effect = Keep | Issue_pair | Clear_pair
type reservation = { scope : Scope.t; selector : selector }
type plan = { attempt : reservation; cookies : cookie_effect }
type selection = Public | Delivered of plan
type approval = { identity : unit ref; selection : selection }
type grant = Plain_grant of bool | Selected of approval
type prepared = { wire : wire; owner : Scope.t; grant : grant }

(* Payload and renderer stay in this request's dynamic binding. Reservation,
   plan, entry and ticket identities contain no reference to the slot. *)
type candidate = { plan : plan; render : browser_renderer }
type state =
  | Empty
  | Reserved of reservation * candidate option
  | Staged of candidate
  | Terminal of terminal_denial
  | Preparing of plan
  | Ready of approval
  | Finished
type entry = Fresh | Active of unit ref | Spent
type browser_context = Render_only of Browser_output.profile | Listener of Browser_origin.t
type slot = {
  scope : Scope.t;
  context : browser_context;
  mutable entry : entry;
  mutable state : state;
  mutable vary_accept : bool;
}

let request_key : slot Eio.Fiber.key = Eio.Fiber.create_key ()
let entry_key : unit ref Eio.Fiber.key = Eio.Fiber.create_key ()

let with_context ?trace ?log_sink context ~clock ~expires fn =
  Scope.with_request ?trace ?log_sink ~clock ~expires @@ fun scope ->
  let slot = { scope; context; entry = Fresh; state = Empty; vary_accept = false } in
  Eio.Fiber.with_binding request_key slot @@ fun () ->
  Fun.protect (fun () -> fn scope)
    ~finally:(fun () -> slot.entry <- Spent; slot.state <- Finished)

let with_browser_request ?trace ?log_sink ~profile =
  with_context ?trace ?log_sink (Render_only profile)

let with_listener_request ?trace ?log_sink ~origin =
  with_context ?trace ?log_sink (Listener origin)

let output_profile = function
  | Render_only profile -> profile
  | Listener origin -> Browser_origin.profile origin

(* Validate Scope (including domain) before looking up mutable fiber state. A
   nested plain Scope can inherit the outer key, but owns no browser slot. *)
let current_slot scope = match Eio.Fiber.get request_key with
  | Some slot when slot.scope == scope -> Some slot
  | _ -> None

let handling_slot scope =
  Scope.check_handling scope;
  match current_slot scope with Some slot -> slot | None -> raise Scope.Invalid_scope

let admitted_slot scope =
  let slot = handling_slot scope in
  match slot.entry, Eio.Fiber.get entry_key with
  | Active id, Some bound when id == bound -> slot
  | _ -> raise Scope.Invalid_scope

let check_browser_entry scope = ignore (admitted_slot scope)
let admits_listener scope origin =
  match (admitted_slot scope).context with
  | Render_only _ -> false
  | Listener listener -> Browser_origin.same_listener listener origin

let check_browser_reservation scope attempt =
  match (admitted_slot scope).state with
  | Reserved (active, None) when active == attempt -> ()
  | _ -> raise Scope.Invalid_scope

let with_browser_entry ?(json_api=false) scope fn =
  let slot = handling_slot scope in
  if slot.entry <> Fresh then raise Scope.Invalid_scope;
  let id = ref () in
  slot.entry <- Active id;
  slot.vary_accept <- json_api;
  Fun.protect (fun () ->
    Eio.Fiber.with_binding entry_key id @@ fun () ->
    let response = fn () in
    check_browser_entry scope;
    response)
    ~finally:(fun () ->
      slot.entry <- Spent;
      (* An inherited child may still be parked inside the operation. *)
      match slot.state with Reserved _ -> slot.state <- Terminal Unavailable | _ -> ())

let make_plan cookies (attempt : reservation) render =
  let slot = admitted_slot attempt.scope in
  match slot.state with
  | Reserved (active, None) when active == attempt ->
      let plan = { attempt; cookies } in
      slot.state <- Reserved (attempt, Some { plan; render });
      plan
  | _ -> raise Scope.Invalid_scope

let unchanged_cookies = make_plan Keep
let after_confirmed_issue = make_plan Issue_pair
let after_confirmed_clear = make_plan Clear_pair

let propagate = function
  | Eio.Time.Timeout as ex -> raise ex
  | ex -> Http_error.propagate ex

let stage_browser scope operation =
  let slot = admitted_slot scope in
  (match slot.state with Empty -> () | _ -> raise Scope.Invalid_scope);
  let attempt = { scope; selector = ref () } in
  slot.state <- Reserved (attempt, None);
  let seal () =
    let result = try operation attempt with ex -> propagate ex; Error Unavailable in
    check_browser_entry scope;
    let deny reason = slot.state <- Terminal reason; Error reason in
    match slot.state, result with
    | Reserved (active, _), Error reason when active == attempt -> deny reason
    | Reserved (active, Some candidate), Ok plan when active == attempt && candidate.plan == plan ->
        slot.state <- Staged candidate;
        Ok (Classified (scope, attempt.selector))
    | Reserved (active, _), Ok _ when active == attempt -> deny Unavailable
    | _ -> raise Scope.Invalid_scope
  in
  Fun.protect seal ~finally:(fun () ->
    match slot.state with
    | Reserved (active, _) when active == attempt -> slot.state <- Terminal Unavailable
    | _ -> ())

let denial_wire ~connection ~head_only reason =
  let status, message, retry = match reason with
    | Denied -> 403, "Forbidden", None | Missing -> 404, "Not found", None
    | Conflict -> 409, "Conflict", None | Invalid_input -> 422, "Invalid input", None
    | Body_too_large -> 413, "Request body too large", None
    | Rate_limited seconds -> 429, "Too many requests", Some seconds
    | Not_acceptable -> 406, "Not acceptable", None
    | Unavailable -> 503, "Service unavailable", None in
  let reply = if reason = Not_acceptable then unacceptable () else make status (Text message) in
  render ~connection ?retry ~head_only reply

let output_effect = function
  | Browser_output.Private_read _ | Private_json_api _ | Validation_errors _ | Clean_form _ | Redirect (_, Unchanged) -> Keep
  | New_session_form _ | Redirect (_, Issue _) -> Issue_pair
  | Redirect (_, Clear) -> Clear_pair

let ready slot selection wire =
  let approval = { identity = ref (); selection } in
  slot.state <- Ready approval;
  { wire; owner = slot.scope; grant = Selected approval }

let deny slot ~connection ~head_only reason = ready slot Public (denial_wire ~connection ~head_only reason)

let prepare_candidate ~connection slot candidate =
  let plan = candidate.plan in
  slot.state <- Preparing plan;
  Fun.protect (fun () ->
    let result = try candidate.render () with ex -> propagate ex; Error Delivery_unavailable in
    Scope.check_writing slot.scope;
    (match slot.state with
     | Preparing active when active == plan -> ()
     | _ -> raise Scope.Invalid_scope);
    let wire = match result with
      | Ok output when output_effect output = plan.cookies ->
          _render_browser ~profile:(output_profile slot.context) ~connection ~vary_accept:slot.vary_accept output
      | Ok _ | Error Delivery_unavailable -> None in
    Scope.check_writing slot.scope;
    match wire with
    | Some wire -> ready slot (Delivered plan) wire
    | None -> deny slot ~connection ~head_only:false Unavailable)
    ~finally:(fun () ->
      match slot.state with Preparing _ -> slot.state <- Finished | _ -> ())

let prepare ?(connection=Close) scope ~head_only reply =
  Scope.check_writing scope;
  let render_plain (plain : plain) =
    Option.iter Scope.check_writing plain.owner;
    render ~connection ~head_only plain in
  match current_slot scope with
  | None ->
      (match reply with
       | Classified _ -> raise Scope.Invalid_scope
       | Plain plain ->
           { wire = render_plain plain; owner = scope; grant = Plain_grant (Option.is_some plain.owner) })
  | Some slot ->
      match slot.state with
      | Ready _ | Preparing _ | Finished -> raise Scope.Invalid_scope
      | Terminal reason -> deny slot ~connection ~head_only reason
      | Reserved _ -> deny slot ~connection ~head_only Unavailable
      | (Empty | Staged _) as available ->
          match reply, available with
          | Plain plain, _ ->
              slot.state <- Finished;
              ready slot Public (render_plain plain)
          | Classified (owner, selector), Staged candidate
            when scope == owner && selector == candidate.plan.attempt.selector && not head_only ->
              prepare_candidate ~connection slot candidate
          | Classified _, _ -> deny slot ~connection ~head_only Unavailable

let wire prepared = prepared.wire

let authorize scope prepared =
  Scope.check_writing scope;
  if scope != prepared.owner then raise Scope.Invalid_scope;
  match prepared.grant with
  | Plain_grant bound -> if bound then Scope.consume_bound scope
  | Selected approval ->
      match current_slot scope with
      | Some ({ state = Ready active; _ } as slot)
        when active.identity == approval.identity && active.selection == approval.selection ->
          slot.state <- Finished;
          Scope.consume_bound scope
      | _ -> raise Scope.Invalid_scope
