open Framework_db
module N = Versioned_notes
module V = Versioned_model
module P = Postgres
module B = Event_bootstrap
module A = Event_after_commit
let ( let* ) = Result.bind
let ok = function Ok v -> v | Error e -> failwith (Error.message e)
let body text = ok (N.input text)
let revision n = V.revision_number (V.revision n)
let number note = Relation.id (V.key note)
let stamp note = Printf.sprintf "%Ld %Ld %s %Ld %Ld" (number note) (revision note) (V.value note)
  (Db_time.to_epoch_ms (V.created_at note)) (Db_time.to_epoch_ms (V.updated_at note))
let audit_table = Query.table "tracked_observations"
let tag = Query.column audit_table "tag" (Sql_type.text ~max_bytes:20 ())
let tag_type = Sql_type.text ~max_bytes:20 ()
let append = Query.insert audit_table ~params:(Sql_type.scalar tag_type) [Query.set tag (Query.param tag_type)] ~returning:(Query.field tag)
let record pool work text = P.Work.with_access ~pool work (fun a ->
  let* _ = P.Work.find a append text in Ok ())
let invalid_input pool =
  let table=Query.table "tracked_notes" in
  let model=Relation.public (Query.Key.identity (Query.column table "id" Sql_type.int64)) in
  let field=Query.column table "body" (Sql_type.text ~max_bytes:120 ()) in
  let descriptor=V.declare model ~history:(Schema.Model_v1.declare table) ~field in
  let count=ref 0 in
  let hooks={V.no_hooks with before=(fun _ _ -> incr count; Ok ())} in
  let binding=ok (P.Versioned.bind ~pool ~hooks descriptor) in
  List.iter (fun s -> assert (P.Versioned.mutate binding (V.Create s)=Error Error.Invalid_data))
    [String.make 121 'x';"a\000z";"\255"];
  assert (!count=0); Ok "invalid"
let checked_mutations pool =
  let labels=ref [] in
  let before work change =
    let label = match change with V.Create _->"creating"|V.Replace _->"replacing"|V.Delete _->"deleting" in
    labels:= label :: !labels;
    let* () = record pool work label in
    match change with V.Create "deny-before" -> Error Error.Conflict | _ -> Ok () in
  let after work event =
    let label = match event with V.Created _->"created"|V.Replaced _->"replaced"|V.Deleted _->"deleted" in
    labels:= label :: !labels;
    let* () = record pool work label in
    match event with V.Created n when V.value n="deny-after" -> Error Error.Conflict | _ -> Ok () in
  let repo=ok (N.of_pool ~hooks:{V.before;after} pool) in
  assert (N.input ""=Error Error.Invalid_data && N.input (String.make 121 'a')=Error Error.Invalid_data);
  assert (N.create repo (body "deny-before")=Error Error.Conflict);
  assert (P.Unit_of_work.run (P.unit_of_work pool) (fun work ->
    assert (N.create ~work repo (body "deny-after")=Error Error.Conflict); Ok ())=Error Error.Rollback_only);
  labels := [];
  let n=ok (N.create repo (body "original")) in
  let n'=ok (N.replace repo n (body "revised")) in
  assert (revision n=1L && revision n'=2L && V.created_at n=V.created_at n' &&
    Db_time.compare (V.updated_at n') (V.updated_at n)>=0);
  assert (N.replace repo n (body "stale")=Error Error.Conflict);
  assert (N.delete repo n=Error Error.Conflict);
  assert (P.Unit_of_work.run (P.unit_of_work pool) (fun work ->
    let* _=N.replace ~work repo n' (body "transient") in Error Error.Conflict)=Error Error.Conflict);
  assert (V.value (Option.get (ok (N.find repo (number n))))="revised");
  ok (N.delete repo n');
  assert (N.delete repo n'=Error Error.Not_found);
  assert (List.rev !labels=["creating";"created";"replacing";"replaced";"replacing";"replaced";"deleting";"deleted"]);
  Ok "hooks"
let veto_after_change pool =
  let table=Query.table "tracked_notes" in
  let id=Query.column table "id" Sql_type.int64 in
  let text=Sql_type.text ~max_bytes:120 () in
  let field=Query.column table "body" text in
  let query=Query.update table ~params:(Sql_type.pair (Sql_type.scalar text) (Sql_type.scalar Sql_type.int64))
    [Query.set field (Query.left (Query.param text))]
    ~where:(Query.equal id (Query.right (Sql_type.scalar text) (Query.param Sql_type.int64))) in
  let outer=ok (N.of_pool pool) in
  let old=ok (N.create outer (body "checks")) in
  let after work _=P.Work.with_access ~pool work (fun a ->
    let* _=P.Work.exec a query ("intervened",number old) in Ok ()) in
  let check=ok (N.of_pool ~hooks:{V.no_hooks with after} pool) in
  assert (N.replace check old (body "should rollback")=Error Error.Conflict);
  let raises=ok (N.of_pool ~hooks:{V.no_hooks with after=(fun _ _->raise Exit)} pool) in
  let caught=P.Unit_of_work.run (P.unit_of_work pool) (fun work ->
    (try ignore (N.delete ~work raises old); failwith "hook did not raise" with Exit -> ()); Ok ()) in
  assert (caught=Error Error.Rollback_only);
  let result=Option.get (ok (N.find outer (number old))) in
  assert (V.value result="checks" && revision result=1L);
  ok (N.delete outer result); Ok "veto"
let recursive pool =
  let back=ref (fun _ -> Error Error.Closed) in
  let before work _ =
    (* A reviewed hook may recover locally. The outer work must still be vetoed. *)
    assert (!back work=Error Error.Concurrent_use); Ok () in
  let repo=ok (N.of_pool ~hooks:{V.no_hooks with before} pool) in
  let inner=ok (N.of_pool pool) in
  back := (fun work -> N.create ~work inner (body "nested"));
  assert (N.create repo (body "outer")=Error Error.Rollback_only);
  Ok "recursion"
let confirm pool =
  let seen = ref false in
  let e=ok (Result.map_error (fun _->Error.Invalid_data) (B.enum ~name:"model.changed" ~version:1 [true,"yes"] ~equal:Bool.equal)) in
  let get x=Result.get_ok x in
  let l=get (B.listener e ~name:"observe" ~version:1 ~order:1 ~slot:0) in
  let handler _=seen:=true;Framework_events.Accept in
  let registry=get (B.registry [B.Event e] [B.Listener l] [B.bind l handler]) in
  let target=get (A.bind registry e) in
  let outcome=A.run ~pool (fun work scope ->
    let after _ _=Result.map_error (fun _->Error.Invalid_data) (Framework_events.defer (A.publisher scope target) true) in
    let* repo=N.of_pool ~hooks:{V.no_hooks with after} pool in
    N.create ~work repo (body "confirmed")) in
  match outcome with
  | Ok r -> assert (!seen && List.length r.notifications=1); Ok "dispatched"
  | Error e -> assert (not !seen); Error e
module Soft = struct
  type note
  type folder
  let table = Query.table "soft_notes"
  let id = Query.Key.identity (Query.column table "id" Sql_type.int64)
  let folder_id = Query.column table "folder_id" (Sql_type.option Sql_type.int64)
  let field = Query.column table "body" (Sql_type.text ~max_bytes:120 ())
  let history = Schema.Model_v1.declare_soft_delete table
  let model : note Relation.model = Relation.soft_delete ~history (Relation.public id)
  let folder : folder Relation.model =
    Relation.public (Query.Key.identity (Query.column (Query.table "tracked_folders") "id" Sql_type.int64))
  let link = Relation.optional ~name:"soft_notes_folder_fk" ~child:model folder_id ~parent:folder
  let children = Relation.has_many link ~limit:4 (Query.field field)
  let declaration = V.declare model ~history ~field
  let migration = Framework_migrate.Migration.create ~version:"20261205010001" ~name:"install_soft_notes_test"
    ~up:[Schema.create_table table (Schema.key_column id :: Schema.column "body" (Sql_type.text ~max_bytes:120 ()) ::
      Schema.column "folder_id" (Sql_type.option Sql_type.int64) :: Schema.Model_v1.columns history);
      Schema.Foreign_key.add (Relation.foreign_key link); Schema.Model_v1.track history] ~down:None
  let report label row =
    Ok (Printf.sprintf "%s %Ld %Ld %b" label (number row) (revision row) (Option.is_some (V.deleted_at row)))
  let run pool action =
    let after _ = function V.Deleted row when V.deleted_at row=None -> Error Error.Conflict | _ -> Ok () in
    let repo = ok (P.Versioned.bind ~pool ~hooks:{V.no_hooks with after} declaration) in
    if action="soft-create" then
      let* event=P.Versioned.mutate repo (V.Create "body") in
      match event with V.Created row -> report "created" row | _ -> Error Error.Invalid_data
    else
      let key = Relation.key model (Int64.of_string Sys.argv.(2)) in
      let find = match action with
        | "soft-live" | "soft-delete" | "soft-delete-rollback" | "soft-delete-stale" -> P.Versioned.find repo
        | "soft-with" -> P.Versioned.find_with_visibility ~visibility:V.With_deleted repo
        | _ -> P.Versioned.find_with_visibility ~visibility:V.Only_deleted repo in
      if action="soft-relation" then
        let* reader = P.Relations.bind ~pool [Relation.Model model;Relation.Model folder] in
        P.Relations.read ~max_queries:1 reader (fun access ->
          let* page = P.Relations.load access children (Relation.key folder 1L) in
          Ok (string_of_int (List.length page.items)))
      else
      let* found = find key in
      match found with
      | None -> Ok "none"
      | Some row ->
        let delete ?work () =
          let* event = P.Versioned.mutate ?work repo (V.Delete row) in
          match event with V.Deleted row -> report "deleted" row | _ -> Error Error.Invalid_data in
        match action with
        | "soft-live" | "soft-with" | "soft-only" -> report "found" row
        | "soft-delete" -> delete ()
        | "soft-delete-stale" ->
            let* text = delete () in
            assert (P.Versioned.mutate repo (V.Replace (row,"wrong"))=Error Error.Conflict);
            Ok text
        | "soft-delete-rollback" ->
            P.Unit_of_work.run (P.unit_of_work pool) (fun work ->
              let* _ = delete ~work () in Error Error.Conflict)
        | "soft-restore" | "soft-restore-wait" ->
            if action="soft-restore-wait" then (print_endline "READY"; if read_line ()<>"CONTINUE" then failwith "control");
            let* restored = P.Versioned.restore repo row in report "restored" restored
        | "soft-force" ->
            let* () = P.Versioned.force_delete repo row in Ok "removed"
        | _ -> failwith "soft deletion action"
end

let run env =
  let action=Sys.argv.(1) in
  let stdenv=(env:>Caqti_eio.stdenv) in
  if action="migrate" then (
    let config=ok (P.Config.migration ~uri:(Sys.getenv "FRAMEWORK_TEST_MIGRATION_URI") ()) in
    let module M = Framework_migrate.Migration in
    let manifest = M.manifest (M.entries N.manifest @ [Soft.migration]) in
    ignore (Result.get_ok (Framework_migrate.Migrator.up ~stdenv config manifest)))
  else if action="soft-grants" then
    List.iter (fun act -> print_endline (Schema.sql act^";"))
      [Schema.Model_v1.read_grant ~login:"framework_app" Soft.history;
       Schema.Model_v1.tombstone_grant ~login:"framework_app" Soft.history]
  else if action="soft-force-grant" then
    print_endline (Schema.sql (Schema.Model_v1.permanent_delete_grant ~login:"framework_app" Soft.history)^";")
  else if action="grants" then List.iter (fun act->print_endline (Schema.sql act^";")) (N.metadata_grants ~login:"framework_app")
  else
    let config=ok (P.Config.runtime ~uri:(Sys.getenv "FRAMEWORK_TEST_APP_URI") ()) in
    let result=P.with_pool ~stdenv config (fun pool ->
      let* repo=N.of_pool pool in
      match action with
      | action when String.starts_with ~prefix:"soft-" action -> Soft.run pool action
      | "veto" -> veto_after_change pool
      | "invalid" -> invalid_input pool
      | "hooks" -> checked_mutations pool | "recursion" -> recursive pool | "confirm" -> confirm pool
      | "create" -> Result.map stamp (N.create repo (body Sys.argv.(2)))
      | _ ->
          let* found=N.find repo (Int64.of_string Sys.argv.(2)) in
          match found with
          | None -> Error Error.Not_found
          | Some n ->
              match action with
              | "find" -> Ok (stamp n)
              | "replace" -> Result.map stamp (N.replace repo n (body Sys.argv.(3)))
              | "wait" -> print_endline "READY"; if read_line ()<>"CONTINUE" then failwith "control";
                          Result.map stamp (N.replace repo n (body Sys.argv.(3)))
              | "relation" ->
                  let* outcome=N.replace_folder_notes repo ~folder:1L ~keys:[V.key n]
                    ~expected:(body (V.value n)) ~replacement:(body "bulk") in
                  assert (outcome=Relation.Change.Changed 1 && N.delete repo n=Error Error.Conflict);
                  let* row=N.find repo (number n) in Ok (stamp (Option.get row))
              | "other-pool" ->
                  P.with_pool ~stdenv config (fun second ->
                    let* repo=N.of_pool second in Result.map stamp (N.replace repo n (body "foreign")))
              | "delete" -> let* ()=N.delete repo n in Ok "deleted"
              | _ -> failwith "fixture action") in
    print_endline (match result with Ok text->text | Error e->Error.message e)
let () = Eio_main.run run
