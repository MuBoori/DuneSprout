open Framework_http_internal
let ( let* ) = Result.bind

(* The frame contains only inert identity and lifetime state. A receipt retaining
   it cannot retain a repository, server runtime or input fields. *)
type frame = {scope : Scope.t; mutable live : bool; mutable attempted : bool}
let key : frame Eio.Fiber.key = Eio.Fiber.create_key ()

let with_frame scope run =
  Reply.check_browser_entry scope;
  (match Eio.Fiber.get key with
   | Some f when f.scope == scope && f.live -> raise Scope.Invalid_scope
   | _ -> ());
  let frame = {scope; live = true; attempted = false} in
  Eio.Fiber.with_binding key frame (fun () ->
    Fun.protect (fun () -> run frame) ~finally:(fun () -> frame.live <- false))

let current scope attempt =
  Reply.check_browser_reservation scope attempt;
  match Eio.Fiber.get key with
  | Some f when f.live && f.scope == scope -> f
  | _ -> raise Scope.Invalid_scope

type binding = {frame : frame; attempt : Reply.reservation}
let bind scope attempt = {frame = current scope attempt; attempt}
let check binding scope attempt =
  if current scope attempt != binding.frame || attempt != binding.attempt then raise Scope.Invalid_scope

let consume frame scope attempt binding =
  check binding scope attempt;
  if binding.frame != frame || frame.attempted then raise Scope.Invalid_scope;
  frame.attempted <- true

type pair = {session : string; csrf : string}
type form_get = {binding : binding; cookies : pair option; peer : Admission.peer}
type home_get = Home of binding * pair
type login_post = Login of binding * pair * string * Account_model.Email.t * Framework_crypto.Password.input * Admission.peer
type logout_post = Logout of binding * pair * string

let token_name = function
  | 'a'..'z' | 'A'..'Z' | '0'..'9' | '!' | '#' | '$' | '%' | '&' | '\'' | '*' | '+' | '-'
  | '.' | '^' | '_' | '`' | '|' | '~' -> true
  | _ -> false

let octet c =
  let n = Char.code c in
  n = 0x21 || n >= 0x23 && n <= 0x2b || n >= 0x2d && n <= 0x3a ||
  n >= 0x3c && n <= 0x5b || n >= 0x5d && n <= 0x7e

let cookie_value value =
  let n = String.length value in
  String.for_all octet value ||
  (n >= 2 && value.[0] = '"' && value.[n-1] = '"' &&
   String.for_all octet (String.sub value 1 (n-2)))

let segment value =
  let ows = function ' ' | '\t' -> true | _ -> false in
  let lo = ref 0 and hi = ref (String.length value) in
  while !lo < !hi && ows value.[!lo] do incr lo done;
  while !hi > !lo && ows value.[!hi-1] do decr hi done;
  String.sub value !lo (!hi - !lo)

let parse_cookies = function
  | Ingress.Absent -> Ok None
  | Multiple -> Error Reply.Denied
  | One line when String.length line > 4096 -> Error Reply.Denied
  | One line ->
      let parts = String.split_on_char ';' line in
      let rec collect seen session csrf = function
        | [] -> (match session, csrf with
            | None, None -> Ok None
            | Some session, Some csrf -> Ok (Some {session; csrf})
            | _ -> Error Reply.Denied)
        | raw :: rest ->
            let part = segment raw in
            match String.index_opt part '=' with
            | None -> Error Reply.Denied
            | Some pos ->
                let name = String.sub part 0 pos in
                let value = String.sub part (pos+1) (String.length part-pos-1) in
                if pos = 0 || List.mem name seen || not (String.for_all token_name name && cookie_value value)
                then Error Reply.Denied
                else let next = collect (name :: seen) in
                  match name with
                  | "__Host-fw-session" | "__Host-fw-csrf" -> Error Reply.Denied
                  | "fw-dev-session" when Account_model.valid_digest value -> next (Some value) csrf rest
                  | "fw-dev-csrf" when Account_model.valid_digest value -> next session (Some value) rest
                  | "fw-dev-session" | "fw-dev-csrf" -> Error Reply.Denied
                  | _ -> next session csrf rest in
      if List.length parts > 32 then Error Reply.Denied else collect [] None None parts

let peer input = match Ingress.direct_peer input with
  | `Tcp (ip, _) -> Option.to_result ~none:Reply.Denied (Admission.peer_of_ipv4 (ip :> string))
  | `Unix _ -> Error Reply.Denied

let form_get scope attempt input =
  let binding = bind scope attempt in
  let* cookies = parse_cookies (Ingress.cookie_field input) in
  let* peer = peer input in
  Ok {binding; cookies; peer}

let required input =
  let* cookies = parse_cookies (Ingress.cookie_field input) in
  Option.to_result ~none:Reply.Denied cookies

let home_get scope attempt input =
  let binding = bind scope attempt in
  let* pair = required input in Ok (Home (binding, pair))

let fields ?(max_bytes=4096) binding scope attempt input cap =
  let decoded = Ingress.urlencoded input ~max_bytes ~max_fields:cap in
  check binding scope attempt;
  Result.map_error (function
    | Ingress.Over_limit -> Reply.Body_too_large
    | Bad_media | Malformed | Too_many_fields -> Reply.Invalid_input) decoded

let csrf_field fields =
  match List.filter (fun (key, _) -> key = "_token") fields with
  | [_, value] -> Ok value
  | _ -> Error Reply.Denied

let canonical_csrf value =
  if Account_model.valid_digest value then Ok value else Error Reply.Denied

let login_post scope attempt input =
  let binding = bind scope attempt in
  let* pair = required input in
  let* peer = peer input in
  let* values = fields binding scope attempt input 3 in
  let* token = csrf_field values in
  match List.remove_assoc "_token" values with
  | ["email", email; "password", password]
  | ["password", password; "email", email] ->
      let* token = canonical_csrf token in
      let* email = Option.to_result ~none:Reply.Invalid_input (Account_model.Email.of_string email) in
      let* password = Result.map_error (fun _ -> Reply.Invalid_input) (Framework_crypto.Password.input password) in
      Ok (Login (binding, pair, token, email, password, peer))
  | _ -> Error Reply.Invalid_input

let logout_post scope attempt input =
  let binding = bind scope attempt in
  let* pair = required input in
  let* values = fields binding scope attempt input 1 in
  let* token = csrf_field values in
  let* token = canonical_csrf token in Ok (Logout (binding, pair, token))

type recipient_read = Recipient_read of binding * pair * Ingress.browser_input
type recipient_change = Recipient_change of binding * pair * string
type recipient_post_read = Recipient_post_read of binding * pair * string

let recipient_read scope attempt input =
  let binding = bind scope attempt in
  if Ingress.browser_method input <> Ingress.Read_get then Error Reply.Denied else
  let* pair = required input in Ok (Recipient_read (binding,pair,input))

type recovery_post = Recovery_post of binding * pair * string * Admission.peer * (string * string) list

let recovery_post ~expected scope attempt input =
  let binding = bind scope attempt in
  if Ingress.browser_method input <> Ingress.Same_origin_post then Error Reply.Denied else
  let* pair = required input in
  let* peer = peer input in
  let* submitted = fields ~max_bytes:8192 binding scope attempt input (1 + List.length expected) in
  let* csrf = csrf_field submitted in
  let* csrf = canonical_csrf csrf in
  let fields = List.remove_assoc "_token" submitted in
  if List.sort String.compare (List.map fst fields) <> List.sort String.compare expected
  then Error Reply.Invalid_input else Ok (Recovery_post (binding,pair,csrf,peer,fields))

module Recipient_form = Framework_core.Recipient_form
module Extended = Recipient_form.Extended

let recipient_form_names names = Result.is_ok (Recipient_form.check_names names)

let recipient_form_envelope ?limits ~max_fields binding scope attempt input =
  let* pair = required input in
  let max_bytes = match limits with
    | None -> Recipient_form.max_body_bytes
    | Some _ -> Extended.max_body_bytes in
  let* supplied = fields ~max_bytes binding scope attempt input max_fields in
  let* token = csrf_field supplied in
  let* token = canonical_csrf token in
  let values = List.remove_assoc Recipient_form.csrf_field supplied in
  let valid = match limits with
    | None -> List.for_all (fun (_,value) -> String.length value <= Recipient_form.max_value_bytes) values
    | Some limits -> Extended.accepts limits values in
  if valid then Ok (pair,token,values) else Error Reply.Invalid_input

let recipient_change ~expected scope attempt input =
  let binding = bind scope attempt in
  if Ingress.browser_method input <> Ingress.Same_origin_post then Error Reply.Denied else
  if not (recipient_form_names expected) then Error Reply.Invalid_input else
  let* pair,token,values = recipient_form_envelope ~max_fields:(1 + List.length expected)
      binding scope attempt input in
  if List.sort String.compare (List.map fst values) <> List.sort String.compare expected
  then Error Reply.Invalid_input else Ok (Recipient_change (binding,pair,token),values)

module V = Framework_core.Validation
type 'a protected_form = {schema : 'a V.t; max_fields : int; limits : Extended.t option}

let protected_form schema =
  let names = V.field_names schema in
  if recipient_form_names names then Some {schema; max_fields = 1 + List.length names; limits=None} else None

let declared_form limits schema =
  let names = Extended.names limits in
  if List.sort String.compare names = List.sort String.compare (V.field_names schema)
  then Some {schema; max_fields = 1 + List.length names; limits=Some limits} else None

let prepare_recipient_form ~form scope attempt input =
  let binding = bind scope attempt in
  if Ingress.browser_method input <> Ingress.Same_origin_post then Error Reply.Denied else
  let* pair,token,values = recipient_form_envelope ?limits:form.limits ~max_fields:form.max_fields binding scope attempt input in
  let names = List.map fst values in
  if List.length names <> List.length (List.sort_uniq String.compare names)
     || not (List.for_all (V.declares_field form.schema) names)
  then Error Reply.Invalid_input else Ok (binding,pair,token,values)

let decode_form form values =
  V.decode form.schema values

let recipient_upload ~policy scope attempt input =
  let binding = bind scope attempt in
  if Ingress.browser_method input <> Ingress.Same_origin_post then Error Reply.Denied else
  let* pair = required input in
  let decoded = Ingress.multipart input policy in
  check binding scope attempt;
  let* submitted,upload = Result.map_error (function
    | Ingress.Multipart_wrong_method | Multipart_invalid Invalid_token -> Reply.Denied
    | Multipart_invalid Over_limit -> Reply.Body_too_large
    | Multipart_invalid (Bad_media | Malformed) -> Reply.Invalid_input) decoded in
  let* token = canonical_csrf submitted in
  Ok (Recipient_change (binding,pair,token),upload)


let parse_recipient_json ~schema scope attempt input =
  let module J = Framework_core.Structured_json in
  let binding = bind scope attempt in
  if Ingress.browser_method input <> Ingress.Same_origin_post then Error Reply.Denied else
  let* pair = required input in
  let envelope = J.object_ (J.map2 (fun token value -> token,value)
    (J.required "_token" (J.string ~max_bytes:64 ())) (J.required "input" schema)) in
  let decoded = Ingress.json input ~limits:(J.limits ~bytes:4096 ~depth:8 ~nodes:64 ~width:12 ~string_bytes:256 ()) envelope in
  check binding scope attempt;
  let* submitted,value = Result.map_error (function
    | Ingress.Wrong_method -> Reply.Denied
    | Invalid_json {reason=J.Byte_limit;_} -> Reply.Body_too_large
    | Invalid_json {path=[J.Field "_token"];_} -> Reply.Denied
    | Wrong_media | Invalid_json _ -> Reply.Invalid_input) decoded in
  let* token = canonical_csrf submitted in
  Ok (binding,pair,token,value)

let recipient_json ~schema scope attempt input =
  let* binding,pair,token,value = parse_recipient_json ~schema scope attempt input in
  Ok (Recipient_post_read (binding,pair,token),value)

let recipient_json_change ~schema scope attempt input =
  let* binding,pair,token,value = parse_recipient_json ~schema scope attempt input in
  Ok (Recipient_change (binding,pair,token),value)
