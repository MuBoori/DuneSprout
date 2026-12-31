open Framework_http_internal
module H = Framework_http.Http
module D = Declaration
module B = Reply.Browser_output
module F = Framework_view.View.Form
module A = Account_service
module G = A.Recipient
let ( let* ) = Result.bind
let checked value = Result.map_error (fun _ -> H.Invalid_declaration) value
let decl value = Option.to_result ~none:H.Invalid_declaration value
let fixed value = Option.to_result ~none:Reply.Unavailable value
let input value = Option.to_result ~none:Reply.Invalid_input value
let terminal result = Result.map_error (function
  | Framework_db.Error.Not_found -> Reply.Denied
  | Conflict -> Reply.Conflict
  | _ -> Reply.Unavailable) result

let field parse name fields = input (Option.bind (List.assoc_opt name fields) parse)
let positive value =
  match Int64.of_string_opt value with
  | Some n when n > 0L && Int64.to_string n = value -> Some n
  | _ -> None

(* Single-line recipient input. Reject controls before trimming spaces. *)
let label value =
  let space n = n = 32 || n = 160 || n = 0x1680 || n >= 0x2000 && n <= 0x200a
    || n = 0x202f || n = 0x205f || n = 0x3000 in
  let length = String.length value in
  let rec scan offset first last =
    if offset = length then
      if last = 0 then None else Some (String.sub value first (last - first))
    else
      let decoded = String.get_utf_8_uchar value offset in
      let n = Uchar.to_int (Uchar.utf_decode_uchar decoded) in
      let next = offset + Uchar.utf_decode_length decoded in
      if not (Uchar.utf_decode_is_valid decoded) || n < 32 || n >= 127 && n <= 159
         || n = 0x2028 || n = 0x2029 then None
      else if space n then scan next first last
      else scan next (min first offset) next in
  if length > 64 then None else scan 0 length 0

let hidden name id = fixed (F.hidden ~name ~value:(Int64.to_string id))
let text name label = fixed (F.text ~name ~label ())

type 'a perform = Framework_db.Postgres.pool -> G.change G.grant -> 'a ->
  (unit, Reply.terminal_denial) result

(* Each protected form keeps its own decoded input type, even on pages
   combining unrelated actions. Scope and grant checks stay in the binder. *)
type submission =
  | Fields of string list * (string * string) list perform
  | Typed : 'a A.Input.protected_form * 'a perform -> submission

let form_post suffix form perform = suffix,Typed (form,perform)

let routes ?read_admission ~slug ~title ~introduction ~render ?(posts=[]) ?(forms=[])
    ~pool ~select ~with_frame ~current () =
  let page = "/account/" ^ slug in
  let name suffix = "accounts." ^ slug ^ "." ^ suffix in
  let catalog role suffix path declare =
    let name = name suffix and policy = "accounts.authenticated" in
    let* path = checked (Framework_core.Safe_url.of_string path) in
    let* destination = checked (D.browser_destination ~role ~name ~path) in
    let* declaration = checked (declare ~name ~path ~policy) in
    Ok (destination,declaration) in
  let declare_read = match read_admission with
    | None -> D.protected_read ~meth:Get
    | Some limit -> G.limited_read limit in
  let* home,home_get = catalog Redirect_get "index" page declare_read in
  let post suffix = catalog Action_post suffix (page ^ "/" ^ suffix) D.protected_post in
  let rec collect acc = function
    | [] -> Ok (List.rev acc)
    | (suffix,submission)::rest ->
        let* destination,declaration = post suffix in
        collect ((destination,declaration,submission)::acc) rest in
  let compact = List.map (fun (suffix,names,perform) -> suffix,Fields (names,perform)) posts in
  let* changes = collect [] (compact @ forms) in
  let destinations = List.map (fun (destination,_,_) -> destination) changes in
  let* target = decl (B.clean_target home) in
  let* layout = decl (B.layout ~title ~introduction) in
  let form suffix submit fields =
    let* form = fixed (F.make ~submit fields) in
    fixed (B.named_action ~destinations ~name:(name suffix) form) in
  let display pool attempt grant =
    let* paragraphs,actions = render ~pool grant form in
    let* document = fixed (B.actions_form layout ~paragraphs actions) in
    let* approved = G.approve_form grant document in
    Ok (Account_browser.form_plan attempt approved) in
  let bind declaration destination uses prepare =
    let stage scope input =
      Reply.stage_browser scope (fun attempt ->
        match pool,current () with
        | Some pool,Some service -> prepare pool service scope attempt input
        | _ -> Error Reply.Unavailable)
      |> Result.map (fun response -> (),response)
      |> Result.map_error (fun _ -> Contract.Forbidden) in
    H.route (Contract.bind_linked_browser declaration ~serves:(D.browser_role destination)
      ~uses ~with_frame ~prepare:stage) select in
  let read pool service scope attempt request =
    let* decoded = A.Input.recipient_read scope attempt request in
    G.with_reader ~pool service scope attempt decoded (fun grant ->
      let* () = match read_admission with None -> Ok () | Some limit -> G.admit_read limit grant in
      display pool attempt grant) in
  let change submission pool service scope attempt request =
    let run perform grant fields =
      let* () = perform pool grant fields in
      Ok (Reply.unchanged_cookies attempt (fun () -> Ok (B.clean_redirect target))) in
    match submission with
    | Fields (expected,perform) ->
        let* decoded,fields = A.Input.recipient_change ~expected scope attempt request in
        G.with_change ~pool service scope attempt decoded (fun grant -> run perform grant fields)
    | Typed (form,perform) ->
        G.with_form_change ~pool ~form service scope attempt request (run perform) in
  let mutation (destination,declaration,submission) =
    bind declaration destination [home] (change submission) in
  Ok (bind home_get home destinations read :: List.map mutation changes)
