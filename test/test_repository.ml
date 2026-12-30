open Framework_db
module N = Demo_data.Notes_repository
module P = Postgres
let get = function Ok v -> v | Error e -> Alcotest.fail (Error.message e)
let input body = match N.decode_create ["body",body] with Ok v -> v | Error _ -> Alcotest.fail "input"
let validation () =
  List.iter (fun fields -> match N.decode_create fields with Error _ -> () | Ok _ -> Alcotest.fail "mass assignment accepted")
    [["body","ok"; "id","4"]; ["body","a"; "body","b"]; ["body",""]; ["body",String.make 4097 'a']; ["body","a\000b"]];
  List.iter (fun s -> match N.parse_id s with Error _ -> () | Ok _ -> Alcotest.fail "invalid id accepted") ["0"; "-1"; "0x12"; "1 OR 1=1"; String.make 100 '1']
let with_repo f = Eio_main.run (fun env ->
  let stdenv = (env :> Caqti_eio.stdenv) in
  let migration = get (P.Config.migration ~uri:(Sys.getenv "FRAMEWORK_TEST_MIGRATION_URI") ()) in
  (match Framework_migrate.Migrator.up ~stdenv migration Demo_data.App_migrations.manifest with
   | Ok _ -> () | Error e -> Alcotest.fail (Framework_migrate.Migrator.message e));
  Eio.Process.run (Eio.Stdenv.process_mgr env)
    [Sys.getenv "FRAMEWORK_TEST_PSQL"; "-Xqw"; "-v"; "ON_ERROR_STOP=1";
     Sys.getenv "FRAMEWORK_TEST_MIGRATION_URI"; "-c";
     "GRANT SELECT, INSERT, UPDATE, DELETE ON public.notes TO framework_app; \
      GRANT USAGE, SELECT ON SEQUENCE public.notes_id_seq TO framework_app"];
  get (P.with_pool ~stdenv (get (P.Config.runtime ~uri:(Sys.getenv "FRAMEWORK_TEST_APP_URI") ())) (fun pool -> f pool (N.of_pool pool))))
let crud () = with_repo (fun _ repo ->
  let hostile = "O'Reilly <script> & ؟'; DROP TABLE notes; --" in
  let note = get (N.create repo (input hostile)) in
  Alcotest.(check string) "body stays data" hostile (N.body note);
  let id = N.id note in
  Alcotest.(check bool) "found" true (get (N.find repo id) <> None);
  let update = match N.decode_update ["body","updated"] with Ok v -> v | Error _ -> Alcotest.fail "update input" in
  Alcotest.(check bool) "updated" true (get (N.update repo id update));
  Alcotest.(check string) "new value" "updated" (N.body (Option.get (get (N.find repo id))));
  Alcotest.(check int) "list" 1 (List.length (get (N.list repo ())));
  let page = get (N.page repo ()) in
  Alcotest.(check (list string)) "notes page" ["updated"] (List.map N.body page.notes);
  assert (page.next = None);
  Alcotest.(check bool) "deleted" true (get (N.delete repo id));
  Alcotest.(check bool) "missing" true (get (N.find repo id) = None);
  Alcotest.(check bool) "missing delete" false (get (N.delete repo id)); Ok ())
let unit_of_work () = with_repo (fun pool repo ->
  let escaped = ref None in
  let result = P.Unit_of_work.run (P.unit_of_work pool) (fun work ->
    escaped := Some work;
    ignore (get (N.create ~work repo (input "first")));
    ignore (get (N.create ~work repo (input "second")));
    assert (List.map N.body (get (N.page ~work repo ())).notes = ["first"; "second"]);
    Error Error.Conflict) in
  (match result with Error Error.Conflict -> () | _ -> Alcotest.fail "transaction result");
  Alcotest.(check int) "all repository writes rolled back" 0 (List.length (get (N.list repo ())));
  (match N.list ~work:(Option.get !escaped) repo () with Error Error.Closed -> () | _ -> Alcotest.fail "escaped work accepted"); Ok ())
let shipped_checksum () =
  let module M = Framework_migrate.Migration in
  let entry = List.find (fun m -> M.name m = "create_notes") (M.entries Demo_data.App_migrations.manifest) in
  Alcotest.(check string) "shipped create_notes checksum"
    "b4087817d0273c67fb92110a76970ddd13637623faee032fae724dfa2132bf52" (M.checksum entry)
let page_ties () = with_repo (fun pool repo ->
  let outcome = P.Unit_of_work.run (P.unit_of_work pool) (fun work ->
    let body = "same note: 'quote', punctuation & spaces" in
    let expected = List.init 17 (fun _ -> N.id (get (N.create ~work repo (input body)))) in
    let first = get (N.page ~work repo ()) in
    let last = get (N.page ~work ~after:(Option.get first.next) repo ()) in
    assert (List.length first.notes = 16 && List.length last.notes = 1 && last.next = None);
    assert (List.map N.id (first.notes @ last.notes) = expected);
    Error Error.Conflict) in
  assert (outcome = Error Error.Conflict && (get (N.page repo ())).notes = []);
  Ok ())
let () = Alcotest.run "repository" ["notes", [
  Alcotest.test_case "shipped checksum" `Quick shipped_checksum;
  Alcotest.test_case "typed write inputs and identifiers" `Quick validation;
  Alcotest.test_case "public notes CRUD" `Quick crud;
  Alcotest.test_case "atomic repository composition" `Quick unit_of_work;
  Alcotest.test_case "continuation across tied note bodies" `Quick page_ties]]
