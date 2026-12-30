(* Owned test app. The data login cannot write any recent-auth receipts. *)
open Framework_http_internal
open Framework_db
module A = Account_service
module R = A.Recent
module B = Reply.Browser_output
module D = Declaration
module H = Framework_http.Http
module Q = Query
module P = Postgres
let ( let* ) = Result.bind

let table = Q.table "recent_probe_entries"
let actor = Q.column table "actor_id" Sql_type.int64
let value = Q.column table "value" Sql_type.int64
let read = Q.find table ~params:(Sql_type.scalar Sql_type.int64) (Q.field value)
  ~where:(Q.equal actor (Q.param Sql_type.int64))
let write =
  let number = Sql_type.(scalar int64) in
  Q.upsert_batch table ~params:(Sql_type.pair number number)
    ~conflict:[Q.Upsert.Field actor] ~update:[Q.Upsert.Field value]
    [Q.set actor (Q.left (Q.param Sql_type.int64)); Q.set value (Q.right number (Q.param Sql_type.int64))]

let terminal result = Result.map_error (function Error.Not_found -> Reply.Denied | _ -> Reply.Unavailable) result
let checked result = Result.map_error (fun _ -> H.Invalid_declaration) result

let routes ~pool ~select ~with_frame ~current =
  let catalog role ~name ~path declare =
    let* path = checked (Framework_core.Safe_url.of_string path) in
    let* destination = checked (D.browser_destination ~role ~name ~path) in
    let* declaration = checked (declare ~name ~path ~policy:"fixture.recent_password") in
    Ok (destination,declaration) in
  let* detail_destination,detail_get = catalog D.Redirect_get ~name:"fixture.recent.read" ~path:"/fixture/recent"
    (D.protected_read ~meth:Get) in
  let* change_destination,change_post = catalog D.Action_post ~name:"fixture.recent.change" ~path:"/fixture/recent/change"
    D.protected_post in
  let* target = Option.to_result ~none:H.Invalid_declaration (B.clean_target detail_destination) in
  let* layout = Option.to_result ~none:H.Invalid_declaration
      (B.layout ~title:"Recent password fixture" ~introduction:"Protected value") in
  let bind declaration destination uses prepare =
    let stage scope input =
      Reply.stage_browser scope (fun attempt ->
        match current () with
        | None -> Error Reply.Unavailable
        | Some service -> prepare service scope attempt input)
      |> Result.map (fun response -> (),response)
      |> Result.map_error (fun _ -> Contract.Forbidden) in
    H.route (Contract.bind_linked_browser declaration ~serves:(D.browser_role destination)
      ~uses ~with_frame ~prepare:stage) select in
  let read_detail service scope attempt input =
    let* decoded = A.Input.recipient_read scope attempt input in
    R.with_reader ~pool R.email service scope attempt decoded (fun grant ->
      let* value = terminal (R.run grant (fun work ->
        R.with_owner ~pool ~work grant (fun ~recipient_id ->
          let* value = P.Work.with_access ~pool work (fun access -> P.Work.find_opt access read recipient_id) in
          Ok (Option.value ~default:0L value)))) in
      let* projection = Option.to_result ~none:Reply.Unavailable (B.projection (Int64.to_string value)) in
      Ok (Reply.unchanged_cookies attempt (fun () -> Ok (B.private_read (B.private_detail layout projection))))) in
  let write_change service scope attempt input =
    let* decoded,_ = A.Input.recipient_change ~expected:[] scope attempt input in
    R.with_change ~pool R.email service scope attempt decoded (fun grant ->
      let* () = terminal (R.run grant (fun work ->
        R.with_owner ~pool ~work grant (fun ~recipient_id ->
          let* count = P.Work.with_access ~pool work (fun access ->
            P.Work.upsert_batch access write [recipient_id,1L]) in
          if count = 1 then Ok () else Error Error.Conflict))) in
      Ok (Reply.unchanged_cookies attempt (fun () -> Ok (B.clean_redirect target)))) in
  Ok [bind detail_get detail_destination [] read_detail;
      bind change_post change_destination [detail_destination] write_change]
