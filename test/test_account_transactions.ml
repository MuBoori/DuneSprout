open Framework_http_internal
module F = Account_service_fixture
module S = Account_service
let ( let* ) = Result.bind

let run ~clock ~server ~tokens ~pool ~read_frame ~unrelated action =
  let logout = String.starts_with ~prefix:"LOGOUT" action in
  let secret = if logout then "" else read_frame () in
  let email = if action = "LOGIN-UNKNOWN" then "absent" else "fixture" in
  let foreign = "B" ^ String.sub F.vector 1 42 in
  let field = if action = "LOGIN-FIELD" || action = "LOGOUT-FIELD" then foreign else F.vector in
  let cookie = if action = "LOGIN-COMPANION" || action = "LOGOUT-COMPANION"
    then "fw-dev-session=" ^ F.vector ^ "; fw-dev-csrf=" ^ foreign else F.pair in
  let cookies =
    if String.ends_with ~suffix:"-NO-PAIR" action then []
    else if String.ends_with ~suffix:"-NO-COMPANION" action then ["cookie","fw-dev-session=" ^ F.vector]
    else if String.ends_with ~suffix:"-FOREIGN-SESSION" action then
      ["cookie","fw-dev-session=" ^ foreign ^ "; fw-dev-csrf=" ^ F.vector]
    else ["cookie",cookie] in
  let headers = ("content-type","application/x-www-form-urlencoded") :: cookies in
  let body = (if logout then "" else "email=" ^ email ^ "%40example.test&password=" ^ secret ^ "&") ^
             (if action = "LOGIN-MISSING" || action = "LOGOUT-MISSING" then "" else "_token=" ^ field) in
  let proofs = ref 0 and exports = ref 0 and providers = ref 0 and verifies = ref 0 in
  let probe slots =
    incr providers;
    if List.exists (String.starts_with ~prefix:"Framework_crypto_internal__Runtime.run") slots then begin
      incr verifies;
      assert (unrelated ());
      if action = "LOGIN-WAIT" then (print_endline "VERIFY"; assert (read_frame () = "GO"))
    end in
  let prior = ref None and stale = ref None in
  ignore (F.with_request clock server tokens ~path:"/login" ~headers:[] ~body:"" ~meth:"GET"
            (fun _ _ attempt _ -> prior := Some attempt; Error Reply.Denied));
  let wire = F.with_request ~on_export:(fun () -> incr exports) clock server tokens
      ~path:(if logout then "/logout" else "/login") ~body ~headers ~meth:"POST" (fun service scope attempt input ->
    let perform () = if logout then
      let* decoded = S.Input.logout_post scope attempt input in
      let* receipt = F.observe_provider_calls probe (fun () -> S.logout service scope attempt decoded) in
      incr proofs;
      assert (F.invalid (fun () -> S.logout service scope attempt decoded));
      assert (F.invalid (fun () -> S.clear_view (Option.get !prior) receipt));
      stale := Some (fun () -> ignore (S.clear_view attempt receipt));
      let bound, target = S.clear_view attempt receipt in
      Ok (Reply.after_confirmed_clear attempt (fun () ->
        Scope.check_writing bound; Ok (F.B.cleared_redirect target)))
    else
      let* decoded = S.Input.login_post scope attempt input in
      let* receipt = F.observe_provider_calls probe (fun () -> S.login service scope attempt decoded) in
      incr proofs;
      assert (F.invalid (fun () -> S.login service scope attempt decoded));
      assert (F.invalid (fun () -> S.issue_view (Option.get !prior) receipt));
      stale := Some (fun () -> ignore (S.issue_view attempt receipt));
      if action = "LOGIN-DISCARD" then Error Reply.Unavailable
      else Ok (F.plan attempt (S.Issued receipt)) in
    if action <> "LOGIN-CHECKOUT" then perform () else
      let synchronize () =
        assert (read_frame () = "QUEUE");
        Eio.Switch.run (fun sw ->
          Eio.Fiber.fork ~sw (fun () ->
            Result.get_ok (Framework_db.Postgres.use pool (fun _ ->
              print_endline "HELD";
              (match read_frame () with
               | "SPEND" -> ignore (Reply.unchanged_cookies attempt (fun () -> Ok (F.B.clean_redirect F.clean_target)))
               | "LIVE" -> Reply.check_browser_reservation scope attempt
               | _ -> failwith "invalid checkout frame");
              Ok ())));
          print_endline "QUEUED") in
      fst (Eio.Fiber.pair perform synchronize)) in
  Option.iter (fun view -> assert (F.invalid view)) !stale;
  let status = List.nth (String.split_on_char ' ' wire.head) 1 in
  let cookies = List.filter (String.starts_with ~prefix:"set-cookie:") (String.split_on_char '\n' wire.head) in
  assert (List.length cookies = (if status = "303" then 2 else 0));
  if status = "429" then begin
    let prefix = "retry-after: " in
    let hints = String.split_on_char '\n' wire.head |> List.filter (String.starts_with ~prefix) in
    match hints with
    | [hint] ->
        let seconds = String.sub hint (String.length prefix) (String.length hint - String.length prefix)
          |> String.trim |> int_of_string in
        assert (seconds >= 1 && seconds <= 60)
    | _ -> failwith "invalid login retry interval"
  end;
  if status = "403" then begin
    let standard = F.with_request clock server tokens ~path:"/login" ~body:"" ~headers:[] ~meth:"POST"
        (fun _ _ _ _ -> Error Reply.Denied) in
    assert (wire.head = standard.head && wire.body = standard.body)
  end;
  if status = "303" && not logout then begin
    let value name =
      let prefix = "set-cookie: " ^ name ^ "=" in
      let line = List.find (String.starts_with ~prefix) cookies in
      let start = String.length prefix in
      String.sub line start (String.index_from line start ';' - start) in
    let digest purpose name =
      let wire = value name in
      assert (wire <> F.vector);
      let token = Result.get_ok (Framework_crypto.Token.parse tokens purpose wire) in
      Result.get_ok (Framework_crypto.Token.digest tokens token) |> Framework_crypto.Token.digest_to_string in
    let session = digest S.Session.value "fw-dev-session" in
    let csrf = digest S.Csrf.value "fw-dev-csrf" in
    let open Framework_db in
    let module Row = Account_model.Session in
    let text = Sql_type.text ~max_bytes:43 () in
    let by_digest = Query.find Row.table ~params:(Sql_type.scalar text) (Query.field Row.csrf_digest)
        ~where:(Query.equal Row.digest (Query.param text)) in
    assert (Postgres.use pool (fun s -> Postgres.find_opt s by_digest session) = Ok (Some csrf))
  end;
  Printf.sprintf "%s %d %d %d %d" status !proofs !exports !verifies !providers
