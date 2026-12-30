module C = Framework_cache
module F = Framework_cache_scoped
module D = Framework_db
module P = D.Postgres
module M = Framework_migrate
module Durable = C.Durable
let get = Result.get_ok
let ( let* ) = Result.bind
let limits = get (C.limits ~entries:16 ~bytes:2048)
let ttl = get (C.ttl_ms 60_000L)
let a = get (C.namespace "alice") and b = get (C.namespace "bob")
let key = get (C.Key.text "title")
let table = D.Query.table "durable_domain"
let id = D.Query.column table "id" D.Sql_type.int64
let state = D.Query.column table "state" D.Sql_type.int64
let create = M.Migration.create ~version:"20261205000001" ~name:"durable_cache"
  ~up:(C.Postgres.install limits @ Durable.install @ [
    D.Schema.create_table table [D.Schema.key_column (D.Query.Key.unique id);
      D.Schema.column "state" D.Sql_type.int64];
    D.Schema.seed_int64_row table [id,1L;state,0L]])
  ~down:None
let manifest = M.Migration.manifest [create]
let guard_migration = M.Migration.create ~version:"20261205000002" ~name:"isolate_cache_producers"
  ~up:Durable.isolate ~down:None
let guarded = M.Migration.manifest [create;guard_migration]
let tags_migration = M.Migration.create ~version:"20261205000003" ~name:"cache_tags"
  ~up:C.Postgres.enable_tags ~down:None
let tagged_manifest = M.Migration.manifest [create;guard_migration;tags_migration]

let update_domain =
  let module Q = D.Query in
  let scalar = D.Sql_type.scalar D.Sql_type.int64 in
  Q.update table ~params:(D.Sql_type.pair scalar scalar)
    [Q.set state (Q.right scalar (Q.param D.Sql_type.int64))]
    ~where:(Q.equal id (Q.left (Q.param D.Sql_type.int64)))

let update pool work value =
  P.Work.with_access ~pool work (fun access ->
    let* n = P.Work.exec access update_domain (1L,value) in
    if n = 1 then Ok () else Error D.Error.Conflict)

let park marker response =
  print_endline marker;
  assert (read_line () = response)

let run env action =
  let stdenv = (env :> Caqti_eio.stdenv) in
  let role =
    if action="produce-bob" || action="reject-bob" then "SETUP"
    else if List.mem action ["produce";"produce-rollback";"produce-paused";"overflow";
                             "saturate";"full";"reject";"reject-paused";"reject-cross"] then "APP"
    else "ACCOUNT" in
  let config = get (P.Config.runtime ~statement_timeout_ms:10000 ~lock_timeout_ms:5000
    ~uri:(Sys.getenv ("FRAMEWORK_TEST_" ^ role ^ "_URI")) ()) in
  get (P.with_pool ~stdenv config (fun pool ->
    (match action with
    | "saturate" ->
        let producer = Durable.producer ~pool a in
        for batch = 0 to 15 do
          get (Durable.run producer (fun _ pending ->
            for offset = 0 to 15 do
              let id = string_of_int ((16 * batch) + offset) in
              assert (F.defer_durable pending (get (F.Key.bool id)) = Ok ())
            done;
            Ok ()))
        done
    | "produce" | "produce-bob" | "produce-rollback" | "produce-paused" | "overflow" | "full"
    | "reject" | "reject-paused" | "reject-cross" | "reject-bob" ->
        let namespace = if action="produce-bob" || action="reject-cross" then b else a in
        let producer = Durable.producer ~pool namespace in
        let result = Durable.run producer (fun work pending ->
          let* () = update pool work (Int64.of_string Sys.argv.(2)) in
          assert (F.defer_durable pending key = Ok ());
          assert (F.defer_durable pending key = Ok ());
          if action="overflow" then (
            for i=1 to 15 do
              assert (F.defer_durable pending (get (F.Key.bool (string_of_int i))) = Ok ())
            done;
            assert (F.defer_durable pending (get (F.Key.bool "extra")) = Error C.Capacity));
          if action="produce-paused" || action="reject-paused" then park "staged" "commit";
          if action="produce-rollback" then Error D.Error.Conflict else Ok ()) in
        if action="produce-rollback" then assert (result = Error D.Error.Conflict)
        else if action="overflow" then assert (result = Error D.Error.Rollback_only)
        else if action="full" then assert (result = Error D.Error.Busy)
        else if String.starts_with ~prefix:"reject" action then assert (Result.is_error result)
        else (get result; park "committed" "exit")
    | "seed" | "refill" | "clear" | "held-fill" ->
        let cache = get (C.Postgres.bind ~pool limits) in
        let alice = C.scope cache a and bob = C.scope cache b in
        if action="seed" then (
          get (C.put alice key ~ttl "old"); get (C.put bob key ~ttl "other"))
        else if action="refill" then get (C.put alice key ~ttl "fresh")
        else if action="clear" then ignore (get (C.invalidate alice key))
        else (
          let clock = Eio.Stdenv.mono_clock env in
          let caller = C.Caller.attach ~clock alice in
          let options = get (C.Caller.policy ~lease:ttl ~wait_ms:0L) in
          let computed () = park "computing" "publish"; Ok "obsolete" in
          assert (C.Caller.get_or_compute caller key ~ttl ~policy:options computed = Ok "fresh"))
    | "tagged-seed" ->
        let cache = get (C.Postgres.bind ~tagged:true ~pool limits) in
        let tag = get (C.Tag.make "record") in
        get (C.put ~tags:[tag] (C.scope cache a) key ~ttl "target");
        get (C.put ~tags:[tag] (C.scope cache b) key ~ttl "keep")
    | "status" | "deliver" | "denied" | "tagged-deliver" ->
        let worker = get (Durable.worker ~tagged:(action="tagged-deliver") ~pool limits) in
        if action="status" then Printf.printf "%d\n%!" (get (Durable.pending worker))
        else if action="denied" then assert (Result.is_error (Durable.deliver worker ~limit:1))
        else Printf.printf "%d\n%!" (get (Durable.deliver worker ~limit:1))
    | _ -> invalid_arg "durable fixture action");
    Ok ()))

let () = Eio_main.run @@ fun env ->
  let stdenv = (env :> Caqti_eio.stdenv) in
  let migration () = get (P.Config.local_migration ~uri:(Sys.getenv "FRAMEWORK_TEST_MIGRATION_URI") ()) in
  match Sys.argv.(1) with
  | ("up" | "isolate" | "blocked-upgrade" | "up-tags") as action ->
      let selected = if action="up" then manifest else if action="up-tags" then tagged_manifest else guarded in
      (match action,M.Migrator.up ~stdenv (migration ()) selected with
       | "blocked-upgrade",Error (M.Migrator.Database _) -> ()
       | "blocked-upgrade",_ -> failwith "expected nonempty outbox upgrade to fail"
       | _,Ok _ -> ()
       | _,Error err -> failwith (M.Migrator.message err))
  | ("enroll-alice" | "enroll-bob" | "revoke-alice") as action ->
      let directive = match action with
        | "enroll-alice" -> Durable.enroll ~login:"framework_app" a
        | "enroll-bob" -> Durable.enroll ~login:"framework_account_setup" b
        | _ -> Durable.revoke_producer ~login:"framework_app" in
      get (P.with_connection ~stdenv (migration ()) (fun session -> P.schema session directive))
  | action -> run env action
