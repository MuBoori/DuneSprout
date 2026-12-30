open Framework_http_internal
open Framework_db
module H = Framework_http.Http
module A = Account_service
module G = A.Recipient
module B = Reply.Browser_output
module J = Framework_core.Structured_json
module V = Framework_core.Validation
module Pg = Postgres
let ( let* ) = Result.bind
let checked result = Result.map_error (fun _ -> H.Invalid_declaration) result

let positive max = J.int64 ~min:1L ~max
let item = J.object_ (J.map2 (fun id count -> id,count)
  (J.required "id" (positive Int64.max_int)) (J.required "count" (positive 10L)))
let items = J.distinct_list ~min_items:1 ~max_items:3 ~key:fst ~compare:Int64.compare item
let multiplier = J.tagged ~tag:"kind" [
  "direct",J.pure 1L;
  "weighted",J.required "factor" (positive 3L);
]
let command = J.object_ (J.map2 (fun items factor ->
    let total = List.fold_left (fun count (_, item_count) -> Int64.add count item_count) 0L items in
    Int64.mul total factor)
  (J.required "items" items) (J.required "operation" multiplier))

let table = Query.table "validation_writes"
let owner = Query.column table "owner" Sql_type.int64
let total = Query.column table "total" Sql_type.int64
let int64 = Sql_type.scalar Sql_type.int64
let replace = Query.update table ~params:(Sql_type.pair int64 int64)
  [Query.set total (Query.left (Query.param Sql_type.int64))]
  ~where:(Query.equal owner (Query.right int64 (Query.param Sql_type.int64)))

let write ~pool (grant : G.change G.grant) value =
  G.run grant (fun work ->
    G.with_owner ~pool ~work grant (fun ~recipient_id ->
      Pg.Work.with_access ~pool work (fun access ->
        let* count = Pg.Work.exec access replace (value,recipient_id) in
        if count = 1 then Ok () else Error Error.Invalid_data)))
  |> Result.map_error (function Error.Not_found -> Reply.Denied | _ -> Reply.Unavailable)

let read ~pool (grant : G.read G.grant) =
  let select = Query.find table ~params:int64 (Query.field total)
      ~where:(Query.equal owner (Query.param Sql_type.int64)) in
  G.run grant (fun work ->
    G.with_owner ~pool ~work grant (fun ~recipient_id ->
      Pg.Work.with_access ~pool work (fun access -> Pg.Work.find_opt access select recipient_id)))
  |> Result.map_error (fun _ -> Reply.Unavailable)

let form =
  V.map2 (fun count _ -> Int64.of_int count)
    (V.required "count" (V.integer ~min:1 ~max:6))
    (V.optional "label" (V.utf8_string ~min_scalars:1 ~max_scalars:64 ~max_bytes:64 ()))
  |> A.Input.protected_form |> Option.get

let desk_fields = ["subject";"detail";"team";"project";"contact";"status";"tag";"reply"]
let desk_schema =
  let decode = V.utf8_string ~min_scalars:1 ~max_scalars:256 ~max_bytes:256 () in
  List.fold_left (fun schema key ->
    V.map2 (fun total value -> Int64.add total (Int64.of_int (String.length value)))
      schema (V.required key decode))
    (V.map (fun value -> Int64.of_int (String.length value)) (V.required "subject" decode))
    (List.tl desk_fields)

module Extended = Framework_core.Recipient_form.Extended
let limits fields = Result.get_ok (Extended.declare fields)
let desk_form =
  assert (Option.is_none (A.Input.protected_form desk_schema));
  let fields = List.rev_map (fun key -> key,256) desk_fields in
  assert (Result.is_error (Extended.declare (("extra",1) :: fields)));
  assert (Result.is_error (Extended.declare ["wrong",-1]));
  assert (Result.is_error (Extended.declare ["wrong",257]));
  assert (Result.is_error (Extended.declare ["_token",1]));
  assert (Result.is_error (Extended.declare ["a",1;"a",2]));
  assert (Option.is_none (A.Input.declared_form (limits (List.tl fields)) desk_schema));
  assert (Option.is_none (A.Input.declared_form (limits (("owner",1) :: List.tl fields)) desk_schema));
  A.Input.declared_form (limits fields) desk_schema |> Option.get

let small_form =
  V.map2 (fun count _ -> Int64.of_int count)
    (V.required "count" (V.integer ~min:1 ~max:5))
    (V.optional "label" (V.string ~min_length:1 ~max_length:64))
  |> A.Input.declared_form (limits ["count",1;"label",2]) |> Option.get

let routes ~pool ~with_frame ~current =
  let* home = checked (Framework_core.Safe_url.of_string "/account") in
  let* home = checked (Declaration.browser_destination ~role:Redirect_get ~name:"accounts.home" ~path:home) in
  let target = Option.get (B.clean_target home) in
  let bind name path run =
    let* path = checked (Framework_core.Safe_url.of_string path) in
    let* declaration = checked (Declaration.protected_post ~name ~path ~policy:"accounts.authenticated") in
    let prepare scope input =
      Reply.stage_browser scope (fun attempt ->
        let* service = Option.to_result ~none:Reply.Unavailable (current ()) in
        run service scope attempt input)
      |> Result.map (fun response -> (),response)
      |> Result.map_error (fun _ -> Contract.Forbidden) in
    Ok (H.route (Contract.bind_linked_browser declaration ~serves:Action_post
      ~uses:[home] ~with_frame ~prepare) (fun () response -> response)) in
  let submit attempt grant value =
    let* () = write ~pool grant value in
    Ok (Reply.unchanged_cookies attempt (fun () -> Ok (B.clean_redirect target))) in
  let submit_json service scope attempt input =
    let* request,value = A.Input.recipient_json_change ~schema:command scope attempt input in
    G.with_change ~pool service scope attempt request (fun grant -> submit attempt grant value) in
  let submit_form service scope attempt input =
    G.with_form_change ~pool ~form service scope attempt input (submit attempt) in
  let preview service scope attempt input =
    G.with_form_reader ~pool ~form service scope attempt input (fun grant _ ->
      let* total = read ~pool grant in
      let* _ = Option.to_result ~none:Reply.Denied total in
      Ok (Reply.unchanged_cookies attempt (fun () -> Ok (B.clean_redirect target)))) in
  let* json = bind "fixture.validation.json" "/validate/json" submit_json in
  let* form_post = bind "fixture.validation.form" "/validate/form" submit_form in
  let* preview_post = bind "fixture.validation.preview" "/validate/form/preview" preview in
  let declared form service scope attempt input =
    G.with_form_change ~pool ~form service scope attempt input (submit attempt) in
  let* limited_post = bind "fixture.validation.limited" "/validate/limited" (declared small_form) in
  let render ~pool:_ _ form =
    let rec inputs = function
      | [] -> Ok []
      | key::rest ->
          let* field = Account_page.text key key in
          let* fields = inputs rest in Ok (field::fields) in
    let* fields = inputs desk_fields in
    let* save = form "save" "Save" fields in
    Ok ([],[save]) in
  let save = Account_page.form_post "save" desk_form (fun pool grant value -> write ~pool grant value) in
  let* pages = Account_page.routes ~slug:"desk" ~title:"Desk" ~introduction:"Private desk"
    ~render ~forms:[save] ~pool:(Some pool) ~select:(fun () response -> response) ~with_frame ~current () in
  Ok (json::form_post::preview_post::limited_post::pages)

let () = Eio_main.run @@ fun env ->
  if Sys.getenv_opt "FRAMEWORK_ENV" <> Some "test" then invalid_arg "owned validation fixture only";
  let stdenv = (env :> Caqti_eio.stdenv) and domain_mgr = Eio.Stdenv.domain_mgr env in
  let local user setting = Result.get_ok (Pg.Config.local_runtime ~user ~uri:(Sys.getenv setting) ()) in
  let auth = local "framework_account" "FRAMEWORK_ACCOUNTS_DATABASE_URL" in
  let data = local "framework_validation" "FRAMEWORK_TEST_VALIDATION_URI" in
  Result.get_ok (Pg.with_pool ~stdenv data (fun pool ->
    Result.get_ok (Account_bootstrap.with_live ~stdenv ~domain_mgr ~config:auth (fun live ->
      let declarations = Result.get_ok (Account_browser.routes_with ~live:(Some live)
        ~select:(fun () response -> response) ~extend:(routes ~pool)) in
      let app = Result.get_ok (H.create declarations) in
      Eio.Switch.run @@ fun sw ->
      ignore (Result.get_ok (Framework_http_bootstrap.run ~sw ~net:(Eio.Stdenv.net env)
        ~clock:(Eio.Stdenv.mono_clock env) ~port:0 ~request_timeout:3.
        ~on_listening:(fun port -> Printf.printf "LISTENING 127.0.0.1:%d\n%!" port) app));
      Ok ()));
    Ok ()))
