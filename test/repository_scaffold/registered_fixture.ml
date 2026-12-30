(* Compile and exercise the unmodified generated repository behind a reviewed pool. *)
module P = Framework_db.Postgres
module D = Framework_db.Error
module R = Bookmarks_repository
let ok = Result.get_ok
let require test = if not test then failwith "registered repository assertion"

let check pool =
  let repo = R.of_pool pool in
  let input text = ok (R.input text) in
  List.iter (fun text -> require (R.input text = Error D.Invalid_data))
    ["";"contains\000NUL";"\255";String.make 257 'x'];
  List.iter (fun id -> require (R.parse_id id = Error D.Invalid_data))
    ["0";"-1";"01";"0x01";"9223372036854775808"];
  require (ok (R.list repo ()) = []);
  let prefix = "Émilie's bookmark " in
  let full_caption = prefix ^ String.make (256 - String.length prefix) 'x' in
  let revised_caption = "Révision $1 — 100%_read" in
  require (R.input (full_caption ^ "x") = Error D.Invalid_data);
  let first = ok (R.create repo (input full_caption)) in
  let second = ok (R.create repo (input "second reviewed entry")) in
  let missing = ok (R.parse_id "9223372036854775807") in
  require (ok (R.find repo missing) = None);
  require (not (ok (R.update repo missing (input "must not alter any row"))));
  require (not (ok (R.delete repo missing)));
  let serialized = R.id_to_string (R.id first) in
  let parsed = ok (R.parse_id serialized) in
  require (R.id_to_string parsed = serialized);
  require (R.text (Option.get (ok (R.find repo parsed))) = full_caption);
  require (ok (R.update repo parsed (input revised_caption)));
  let rows = ok (R.list repo ()) in
  require (List.map R.text rows = [revised_caption;"second reviewed entry"]);
  require (R.text (Option.get (ok (R.find repo (R.id second)))) = "second reviewed entry");
  let manager = P.unit_of_work pool in
  let rolled_back = P.Unit_of_work.run manager (fun work ->
    let provisional = ok (R.create ~work repo (input "provisional entry")) in
    require (Option.is_some (ok (R.find ~work repo (R.id provisional))));
    require (ok (R.delete ~work repo (R.id second)));
    Error D.Conflict) in
  require (rolled_back = Error D.Conflict);
  require (List.map R.text (ok (R.list repo ())) = [revised_caption;"second reviewed entry"]);
  require (ok (R.delete repo (R.id first)));
  require (not (ok (R.delete repo (R.id first))));
  print_endline "Generated repository CRUD and scoped rollback passed."

let () = Eio_main.run @@ fun env ->
  if Sys.getenv_opt "FRAMEWORK_ENV" <> Some "test" then invalid_arg "owned fixture only";
  let uri = Sys.getenv "FRAMEWORK_TEST_REPOSITORY_URI" in
  let config = ok (P.Config.local_runtime ~user:"framework_app" ~uri ()) in
  let stdenv = (env :> Caqti_eio.stdenv) in
  ok (P.with_pool ~stdenv config (fun pool ->
    match Sys.argv.(1) with
    | "crud" -> check pool; Ok ()
    | "denied" ->
        require (Result.is_error (R.list (R.of_pool pool) ()));
        print_endline "Runtime grants have not been registered."; Ok ()
    | "invalid-return" ->
        let repo = R.of_pool pool in
        require (R.create repo (ok (R.input "must roll back")) = Error D.Invalid_data);
        print_endline "Invalid stored identity rolled back."; Ok ()
    | _ -> invalid_arg "unknown fixture action"))
