(* Owned test composition for the unchanged generated policy source. *)
open Framework_http_internal
open Framework_db
module H = Framework_http.Http
module D = Declaration
module B = Reply.Browser_output
module A = Account_service
module G = A.Recipient
module Policy = Owned_note_policy
module Q = Query
module S = Sql_type
module W = Postgres.Work
let ( let* ) = Result.bind
let checked result = Result.map_error (fun _ -> H.Invalid_declaration) result
let terminal result = Result.map_error (function
  | Error.Not_found -> Reply.Denied
  | Error.Conflict -> Reply.Conflict
  | _ -> Reply.Unavailable) result

let table = Q.table "fw_owner_notes"
let n = S.int64
let text = S.text ~max_bytes:160 ()
let id = Q.column table "id" n
let owner = Q.column table "owner_id" n
let body = Q.column table "body" text
let revision = Q.column table "revision" n
let scalar = S.scalar
let number = scalar n
let key = S.pair number number
let choose_owner () = Q.left (Q.param n)
let select = Q.find table ~params:key
  (Q.pair (Q.field owner) (Q.pair (Q.field revision) (Q.field body)))
  ~where:(Q.and_ (Q.equal owner (choose_owner ())) (Q.equal id (Q.right number (Q.param n))))

let data = S.pair number (S.pair number (scalar text))
let values parameter = Q.right key (Q.right number parameter)
let change = Q.update table ~params:(S.pair key data)
    [Q.set revision (values (Q.left (Q.param n)));
     Q.set body (values (Q.right number (Q.param text)))]
  ~where:(Q.and_ (Q.equal owner (Q.left (choose_owner ())))
    (Q.and_ (Q.equal id (Q.left (Q.right number (Q.param n))))
      (Q.equal revision (Q.right key (choose_owner ())))))

let routes ~pool ~select:render ~with_frame ~current =
  let policy = "fixture.policy.owned_note" in
  let declare role suffix path declare =
    let name = "fixture.policy." ^ suffix in
    let* path = checked (Framework_core.Safe_url.of_string path) in
    let* destination = checked (D.browser_destination ~role ~name ~path) in
    let* declaration = checked (declare ~name ~path ~policy) in
    Ok (destination,declaration) in
  let* destination,view = declare Redirect_get "view" "/account/policy-note" (D.protected_read ~meth:Get) in
  let* invalid_destination,invalid = declare Redirect_get "mismatch" "/account/policy-mismatch" (D.protected_read ~meth:Get) in
  let* action,post = declare Action_post "change" "/account/policy-note/change" D.protected_post in
  let redirect = Option.get (B.clean_target destination) in
  let layout = Option.get (B.layout ~title:"Policy fixture" ~introduction:"Owned policy note") in
  let bind destination declaration uses run =
    let prepare scope input =
      Reply.stage_browser scope (fun attempt ->
        match pool,current () with
        | Some pool,Some service -> run pool service scope attempt input
        | _ -> Error Reply.Unavailable)
      |> Result.map (fun response -> (),response)
      |> Result.map_error (fun _ -> Contract.Forbidden) in
    H.route (Contract.bind_linked_browser declaration ~serves:(D.browser_role destination)
      ~uses ~with_frame ~prepare) render in
  let load ~pool work ~owner_id =
    W.with_access ~pool work (fun access ->
      let* row = W.find_opt access select (owner_id,1L) in
      Option.to_result ~none:Error.Not_found row) in
  let owner (owner,_) = owner in
  let read mismatch pool service scope attempt input =
    let* input = A.Input.recipient_read scope attempt input in
    G.with_reader ~pool service scope attempt input (fun grant ->
      let owner record = if mismatch then Int64.succ (owner record) else owner record in
      let project (_,( _,text)) = if mismatch then failwith "foreign projection ran" else text in
      let* text = terminal (Policy.view ~pool grant ~load:(load ~pool) ~owner ~project) in
      let value = Option.get (B.projection text) in
      Ok (Reply.unchanged_cookies attempt (fun () -> Ok (B.private_read (B.private_detail layout value))))) in
  let mutate pool service scope attempt input =
    let* input,fields = A.Input.recipient_change ~expected:["body"] scope attempt input in
    let replacement = List.assoc "body" fields in
    G.with_change ~pool service scope attempt input (fun grant ->
      let apply work ~owner_id (_,(revision,_)) =
        if revision = Int64.max_int then Error Error.Conflict else
        let* rows = W.with_access ~pool work (fun access ->
          W.exec access change ((owner_id,1L),(revision,(Int64.succ revision,replacement)))) in
        match rows with 1 -> Ok () | 0 -> Error Error.Not_found | _ -> Error Error.Invalid_data in
      let* () = terminal (Policy.change ~pool grant ~load:(load ~pool) ~owner ~apply) in
      Ok (Reply.unchanged_cookies attempt (fun () -> Ok (B.clean_redirect redirect)))) in
  Ok [bind destination view [] (read false); bind invalid_destination invalid [] (read true);
      bind action post [destination] mutate]
