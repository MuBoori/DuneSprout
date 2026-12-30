module C = Framework_cache
module D = Framework_db
module P = D.Postgres
module M = Framework_migrate
let get = Result.get_ok
let limits = get (C.limits ~entries:5 ~bytes:120)
let ttl = get (C.ttl_ms 60_000L)
let short = get (C.ttl_ms 20L)
let namespace cache value = C.scope cache (get (C.namespace value))
let lock = get (C.lock_key "fill")
let domain = D.Query.table "fw_cache_fixture_domain"
let domain_id = D.Query.column domain "id" D.Sql_type.int64
let domain_value = D.Query.column domain "value" D.Sql_type.int64
let migration = M.Migration.create ~version:"20261205000001" ~name:"cache_tables"
  ~up:(C.Postgres.install limits @ [
    D.Schema.create_table domain [D.Schema.key_column (D.Query.Key.unique domain_id);
      D.Schema.column "value" D.Sql_type.int64];
    D.Schema.seed_int64_row domain [domain_id,1L;domain_value,0L]])
  ~down:(Some (D.Schema.drop_table domain :: C.Postgres.remove))
let manifest = M.Migration.manifest [migration]
let tags_migration = M.Migration.create ~version:"20261205000002" ~name:"cache_tags"
  ~up:C.Postgres.enable_tags ~down:None
let tagged_manifest = M.Migration.manifest [migration;tags_migration]

let update_domain =
  let module Q = D.Query in
  let scalar = D.Sql_type.scalar D.Sql_type.int64 in
  Q.update domain ~params:(D.Sql_type.pair scalar scalar)
    [Q.set domain_value (Q.right scalar (Q.param D.Sql_type.int64))]
    ~where:(Q.equal domain_id (Q.left (Q.param D.Sql_type.int64)))

let lifecycle ~clock pool action =
  let module A = C.After_commit in
  let module Reader = Framework_cache_scoped in
  let ( let* ) = Result.bind in
  let cache = get (C.Postgres.bind ~pool limits) in
  let scope = namespace cache "lifecycle" in
  let key = get (C.Key.counter "origin") in
  let stage pending caller = Reader.defer_invalidate pending caller key in
  let replace work value = P.Work.with_access ~pool work (fun access ->
    let* affected = P.Work.exec access update_domain (1L,value) in
    if affected = 1 then Ok () else Error D.Error.Conflict) in
  let run value f = A.run ~pool (fun work pending ->
    let* () = replace work value in
    C.Caller.with_caller ~clock scope (fun caller -> f pending caller)) in
  let park () = print_endline "staged"; assert (read_line () = "commit") in
  match action with
  | "lifecycle-seed" -> assert (C.put scope key ~ttl 0L = Ok ())
  | "lifecycle-rollback" ->
      assert (run 1L (fun pending caller ->
        assert (stage pending caller = Ok ()); Error D.Error.Conflict) = Error D.Error.Conflict)
  | "lifecycle-overflow" ->
      assert (run 3L (fun pending caller ->
        for _ = 1 to 16 do assert (stage pending caller = Ok ()) done;
        assert (stage pending caller = Error C.Capacity);
        Ok ()) = Error D.Error.Rollback_only)
  | "lifecycle-foreign" ->
      assert (run 4L (fun pending caller ->
        Eio.Switch.run (fun sw ->
          Eio.Fiber.fork ~sw (fun () -> assert (stage pending caller = Error C.Unavailable)));
        Ok ()) = Error D.Error.Rollback_only)
  | "lifecycle-commit" ->
      let confirmed = get (run 2L (fun pending caller ->
        assert (stage pending caller = Ok ());
        assert (stage pending caller = Ok ());
        park ();
        Ok pending)) in
      assert (confirmed.invalidations = [A.Finished (Ok true);A.Finished (Ok false)]);
      let current = C.Caller.attach ~clock scope in
      assert (stage confirmed.value current = Error C.Unavailable);
      assert (C.get scope key = Ok None)
  | "lifecycle-failed" ->
      let confirmed = get (run 5L (fun pending caller ->
        assert (stage pending caller = Ok ());
        park ();
        Ok 5)) in
      assert (confirmed.value = 5 && confirmed.invalidations = [A.Finished (Error C.Unavailable)])
  | _ -> invalid_arg "unknown lifecycle action"

let tagged ~clock pool action =
  let module R = Framework_cache_scoped in
  let tag = get (R.Tag.make "expiry") in
  let key = get (R.Key.text "value") and unrelated = get (R.Key.bool "unrelated") in
  let caller cache name = C.Caller.attach ~clock (namespace cache name) in
  match action with
  | "tags-before" ->
      assert (Result.is_error (C.Postgres.bind ~tagged:true ~pool limits));
      let legacy = caller (get (C.Postgres.bind ~pool limits)) "first" in
      assert (R.put ~tags:[tag] legacy key ~ttl "legacy" = Error C.Configuration);
      assert (R.put legacy key ~ttl "legacy" = Ok ());
      print_endline "legacy-ready";
      assert (read_line () = "upgraded");
      assert (Result.is_error (R.get legacy key))
  | "tags-counter-fill" | "tags-counter-increment" ->
      let limits = get (C.limits ~entries:1 ~bytes:32) in
      let cache = get (C.Postgres.bind ~tagged:true ~pool limits) in
      let scope = caller cache "one" in
      let key = get (R.Key.counter "counter") in
      if action = "tags-counter-fill" then (
        let policy = get (R.policy ~lease:ttl ~wait_ms:0L) in
        let compute () =
          print_endline "computing";
          assert (read_line () = "publish");
          Ok 42L in
        assert (R.get_or_compute ~tags:[tag] scope key ~ttl ~policy compute = Ok 3L);
        assert (R.get scope key = Ok (Some 3L));
        assert (R.invalidate scope key = Ok true))
      else (
        assert (R.increment scope key ~initial:1L ~delta:2L ~ttl = Ok 3L);
        assert (R.invalidate_tag scope tag = Ok 0))
  | "tags-one-fill" | "tags-one-fill-expired" | "tags-one-replace" | "tags-one-replace-expired" ->
      let limits = get (C.limits ~entries:1 ~bytes:32) in
      let cache = get (C.Postgres.bind ~tagged:true ~pool limits) in
      let scope = caller cache "one" in
      let lease = if action = "tags-one-fill-expired" then short else ttl in
      let policy = get (R.policy ~lease ~wait_ms:0L) in
      if String.starts_with ~prefix:"tags-one-fill" action then (
        let compute () =
          print_endline "computing";
          assert (read_line () = "publish");
          Ok "obsolete" in
        assert (R.get_or_compute ~tags:[tag] scope key ~ttl ~policy compute = Error R.Lease_lost))
      else (
        assert (R.put ~tags:[tag] scope key ~ttl (String.make 40 'x') = Error R.Capacity);
        if action = "tags-one-replace" then
          assert (R.get_or_compute ~tags:[tag] scope key ~ttl ~policy (fun () ->
            failwith "oversize write retired the active fence") = Error R.Wait_timeout);
        assert (R.add ~tags:[tag] scope key ~ttl "replacement" = Ok true);
        assert (R.invalidate_tag scope tag = Ok 1))
  | "tags-bulk-seed" | "tags-bulk-clear" | "tags-isolation-clear" ->
      let limits = get (C.limits ~entries:256 ~bytes:65_536) in
      let cache = get (C.Postgres.bind ~tagged:true ~pool limits) in
      let bulk = caller cache "bulk" in
      if action = "tags-bulk-seed" then (
        for idx = 1 to 254 do
          assert (R.add ~tags:[tag] bulk (get (R.Key.bool (string_of_int idx))) ~ttl true = Ok true)
        done;
        assert (R.put bulk unrelated ~ttl true = Error R.Capacity))
      else if action = "tags-isolation-clear" then (
        assert (R.invalidate_tag (caller cache "second") tag = Ok 1);
        assert (R.invalidate (caller cache "first") unrelated = Ok true))
      else (
        assert (R.invalidate_tag bulk tag = Ok 254);
        assert (R.get bulk (get (R.Key.bool "254")) = Ok None);
        assert (R.get (caller cache "second") key = Ok (Some "isolated"));
        assert (R.get (caller cache "first") unrelated = Ok (Some true)))
  | _ ->
      assert (Result.is_error (C.Postgres.bind ~pool limits));
      let cache = get (C.Postgres.bind ~tagged:true ~pool limits) in
      let first = caller cache "first" and second = caller cache "second" in
      let policy = get (R.policy ~lease:ttl ~wait_ms:1000L) in
      match action with
      | "tags-seed" ->
          assert (R.get first key = Ok (Some "legacy"));
          assert (R.put ~tags:[tag] first key ~ttl "old" = Ok ());
          assert (R.touch first key ~ttl = Ok true);
          assert (R.put ~tags:[tag] second key ~ttl "isolated" = Ok ());
          assert (R.put first unrelated ~ttl true = Ok ());
          let huge = get (R.Tag.make (String.make 48 'z')) in
          let excessive = get (R.Tag.make (String.make 48 'q')) in
          assert (R.put ~tags:[huge;excessive] first key ~ttl "overweight" = Error C.Capacity);
          assert (R.get first key = Ok (Some "old"))
      | "tags-invalidate-value" ->
          assert (R.invalidate_tag first tag = Ok 1);
          assert (R.invalidate_tag first tag = Ok 0);
          assert (R.get first key = Ok None);
          assert (R.get second key = Ok (Some "isolated"));
          assert (R.get first unrelated = Ok (Some true))
      | "tags-fill" | "tags-fill-aba" | "tags-untagged-fill" ->
          let compute () =
            print_endline "computing";
            assert (read_line () = "publish");
            Ok "retired" in
          let tags = if action = "tags-untagged-fill" then [] else [tag] in
          let result = R.get_or_compute ~tags first key ~ttl ~policy compute in
          if action <> "tags-fill-aba" then (
            assert (result = Error R.Lease_lost);
            assert (R.get first key = Ok None))
          else (
            assert (result = Ok "fresh");
            assert (R.get first key = Ok (Some "fresh")))
      | "tags-explicit" ->
          assert (R.put ~tags:[tag] first key ~ttl "explicit" = Ok ())
      | "tags-invalidate-fill" -> assert (R.invalidate_tag first tag = Ok 0)
      | "tags-successor" ->
          assert (R.get_or_compute ~tags:[tag] first key ~ttl ~policy (fun () -> Ok "fresh") = Ok "fresh");
          assert (R.get second key = Ok (Some "isolated"));
          assert (R.get first unrelated = Ok (Some true))
      | _ -> invalid_arg "unknown tag action"

let renew pool action =
  let tagged = action = "lease-renew-tagged" in
  let limits = if tagged then get (C.limits ~entries:1 ~bytes:32) else limits in
  let cache = get (C.Postgres.bind ~tagged ~pool limits) in
  let a = namespace cache "lease-renew" in
  let initial = get (C.ttl_ms 30_000L) and short = get (C.ttl_ms 200L) in
  let ready marker reply = print_endline marker; assert (read_line () = reply) in
  let claim ttl = Option.get (get (C.acquire a lock ~ttl)) in
  match action with
  | "lease-renew-live" ->
      let owner = claim initial in
      assert (C.renew (namespace cache "other") owner ~ttl = Error C.Invalid_input);
      let duplicate = get (C.Postgres.bind ~pool limits) in
      assert (C.renew (namespace duplicate "lease-renew") owner ~ttl = Error C.Invalid_input);
      ready "claimed" "renew";
      assert (C.renew a owner ~ttl = Ok true);
      assert (C.renew a owner ~ttl:short = Ok true);
      ready "renewed" "release";
      assert (C.release a owner = Ok true);
      assert (C.renew a owner ~ttl = Ok false)
  | "lease-renew-contender" ->
      ready "ready" "probe";
      assert (C.acquire a lock ~ttl = Ok None)
  | "lease-renew-expired" ->
      let old = claim short in
      ready "claimed" "expired";
      assert (C.renew a old ~ttl = Ok false);
      ready "expired" "replaced";
      assert (C.renew a old ~ttl = Ok false);
      assert (C.release a old = Ok false)
  | "lease-renew-successor" ->
      let current = claim initial in
      ready "claimed" "release";
      assert (C.renew a current ~ttl = Ok true);
      assert (C.release a current = Ok true)
  | "lease-renew-revoked" ->
      let owner = claim initial in
      ready "claimed" "renew";
      assert (C.renew a owner ~ttl = Error C.Unavailable);
      ready "denied" "restore";
      assert (C.renew a owner ~ttl = Ok true);
      assert (C.release a owner = Ok true)
  | "lease-renew-overflow" ->
      let owner = claim initial in
      ready "claimed" "renew";
      assert (C.renew a owner ~ttl = Error C.Overflow);
      ready "overflow" "release";
      assert (C.release a owner = Ok true)
  | "lease-renew-race" | "lease-renew-tagged" ->
      for _ = 1 to 8 do
        let owner = claim initial in
        let (renewed,released) = Eio.Fiber.pair
          (fun () -> C.renew a owner ~ttl)
          (fun () -> C.release a owner) in
        assert (Result.is_ok renewed && released = Ok true);
        assert (C.renew a owner ~ttl = Ok false)
      done
  | _ -> invalid_arg "unknown lease renewal action"

let runtime env action =
  let stdenv = (env :> Caqti_eio.stdenv) in
  let config = get (P.Config.runtime ~max_connections:6 ~max_waiting:16 ~lock_timeout_ms:5000
    ~statement_timeout_ms:10000 ~uri:(Sys.getenv "FRAMEWORK_TEST_APP_URI") ()) in
  get (P.with_pool ~stdenv config (fun pool ->
    (match action with
    | mode when String.starts_with ~prefix:"lifecycle-" mode ->
        lifecycle ~clock:(Eio.Stdenv.mono_clock env) pool mode
    | mode when String.starts_with ~prefix:"tags-" mode -> tagged ~clock:(Eio.Stdenv.mono_clock env) pool mode
    | mode when String.starts_with ~prefix:"lease-renew-" mode -> renew pool mode
    | "absent" -> assert (Result.is_error (C.Postgres.bind ~pool limits))
    | "denied" -> assert (C.Postgres.bind ~pool limits = Error C.Unavailable)
    | "reset-live" ->
        let cache = get (C.Postgres.bind ~pool limits) in
        let old = namespace cache "reset" in
        let stale = Option.get (get (C.acquire old lock ~ttl)) in
        print_endline "ready";
        assert (read_line () = "reset");
        let fresh_cache = get (C.Postgres.bind ~pool limits) in
        let fresh = namespace fresh_cache "reset" in
        let owner = Option.get (get (C.acquire fresh lock ~ttl)) in
        assert (C.release old stale = Error C.Configuration);
        assert (C.renew old stale ~ttl = Error C.Configuration);
        assert (C.release fresh stale = Error C.Invalid_input);
        assert (C.renew fresh stale ~ttl = Error C.Invalid_input);
        assert (C.acquire fresh lock ~ttl = Ok None);
        assert (C.release fresh owner = Ok true)
    | ("fill-held" | "fill-expiring" | "fill-wait" | "fill-timeout" | "fill-successor" | "fill-invalidate") as action ->
        let cache = get (C.Postgres.bind ~pool limits) in
        let scope = namespace cache "flight" in
        let caller = C.Caller.attach ~clock:(Eio.Stdenv.mono_clock env) scope in
        let key = get (C.Key.text "value") in
        let millis = if action="fill-expiring" then 250L else 30000L in
        let lease = get (C.ttl_ms millis) in
        let wait_ms = if action="fill-timeout" then 60L else 3000L in
        let policy = get (C.Caller.policy ~lease ~wait_ms) in
        let fill value () = Ok value in
        let blocked () =
          print_endline "computing";
          assert (read_line () = "publish");
          Ok "original" in
        let output result = match result with
          | Ok value -> print_endline value
          | Error C.Caller.Lease_lost -> print_endline "lease-lost"
          | Error C.Caller.Wait_timeout -> print_endline "wait-timeout"
          | Error _ -> failwith "unexpected cache fill result" in
        if action="fill-invalidate" then
          ignore (get (C.Caller.invalidate caller key))
        else (
          let compute = match action with
            | "fill-held" | "fill-expiring" -> blocked
            | "fill-wait" | "fill-timeout" ->
                print_endline "waiting";
                (fun () -> failwith "a competing process computed")
            | _ -> fill "successor" in
          output (C.Caller.get_or_compute caller key ~ttl ~policy compute))
    | "contract" ->
        let cache = get (C.Postgres.bind ~pool limits) in
        let another = get (C.Postgres.bind ~pool limits) in
        assert (C.Postgres.bind ~pool (get (C.limits ~entries:6 ~bytes:120)) = Error C.Configuration);
        let a = namespace cache "alice" and same_a = namespace another "alice"
        and b = namespace cache "bob" in
        let memo = get (C.Key.text ~max_bytes:60 "memo") and counter = get (C.Key.counter "total") in
        let absent = get (C.Key.bool "absent") in
        assert (C.get a memo = Ok None);
        assert (C.touch a absent ~ttl = Ok false);
        assert (C.put a memo ~ttl "سلام" = Ok ());
        assert (C.get same_a memo = Ok (Some "سلام"));
        assert (C.get b memo = Ok None);
        assert (C.put a memo ~ttl (String.make 61 'x') = Error C.Invalid_input);
        assert (C.put b memo ~ttl (String.make 60 'x') = Ok ());
        assert (C.put a (get (C.Key.text "extra")) ~ttl (String.make 60 'y') = Error C.Capacity);
        assert (C.get b memo = Ok (Some (String.make 60 'x')));
        assert (C.invalidate b memo = Ok true);
        assert (C.invalidate b memo = Ok false);
        let racers = [a;same_a;a;same_a;a;same_a] in
        let wins = Eio.Fiber.List.map (fun scope -> get (C.add scope absent ~ttl true)) racers in
        assert (List.length (List.filter Fun.id wins) = 1);
        Eio.Fiber.List.iter (fun scope ->
          for _ = 1 to 10 do ignore (get (C.increment scope counter ~initial:0L ~delta:1L ~ttl)) done) racers;
        assert (C.get a counter = Ok (Some 60L));
        assert (C.increment a counter ~initial:0L ~delta:Int64.max_int ~ttl = Error C.Overflow);
        assert (C.get same_a counter = Ok (Some 60L));
        let lease = Option.get (get (C.acquire a lock ~ttl:short)) in
        assert (C.release b lease = Error C.Invalid_input);
        assert (C.release same_a lease = Error C.Invalid_input);
        Eio.Time.sleep (Eio.Stdenv.clock env) 0.05;
        let acquired = Eio.Fiber.List.map (fun scope ->
          Option.map (fun owner -> scope,owner) (get (C.acquire scope lock ~ttl))) racers |> List.filter_map Fun.id in
        let owner_scope,owner = match acquired with [x] -> x | _ -> assert false in
        assert (C.release a lease = Ok false);
        let separate = Option.get (get (C.acquire b lock ~ttl)) in
        assert (C.release b separate = Ok true);
        assert (C.release owner_scope owner = Ok true);
        assert (C.release owner_scope owner = Ok false);
        let aged = get (C.Key.text "aged") in
        assert (C.put b aged ~ttl:short "gone" = Ok ());
        Eio.Time.sleep (Eio.Stdenv.clock env) 0.05;
        assert (C.get b aged = Ok None);
        assert (C.touch b aged ~ttl = Ok false);
        assert (C.touch a memo ~ttl = Ok true);
        assert (C.invalidate a memo = Ok true);
        assert (C.invalidate b aged = Ok false);
        assert (C.invalidate a absent = Ok true);
        assert (C.invalidate a counter = Ok true);
        let longest_scope = namespace cache (String.make 64 'a') in
        let longest_key = get (C.Key.bool (String.make 96 'b')) in
        assert (C.get longest_scope longest_key = Ok None);
        let expiring = get (C.ttl_ms 100L) in
        for index = 0 to 4 do
          assert (C.put b (get (C.Key.bool (string_of_int index))) ~ttl:expiring true = Ok ())
        done;
        Eio.Time.sleep (Eio.Stdenv.clock env) 0.15;
        assert (C.put a absent ~ttl true = Ok ());
        assert (C.get b (get (C.Key.bool "0")) = Ok None)
    | _ -> invalid_arg "unknown cache action");
    Ok ()))

let () = Eio_main.run @@ fun env ->
  match Sys.argv.(1) with
  | ("up" | "down" | "up-tags") as action ->
      let config = get (P.Config.local_migration ~uri:(Sys.getenv "FRAMEWORK_TEST_MIGRATION_URI") ()) in
      let stdenv = (env :> Caqti_eio.stdenv) in
      let result = if action = "up-tags" then M.Migrator.up ~stdenv config tagged_manifest
        else if action = "up" then M.Migrator.up ~stdenv config manifest
        else M.Migrator.rollback ~stdenv config ~steps:1 manifest in
      (match result with Ok _ -> () | Error err -> failwith (M.Migrator.message err))
  | action -> runtime env action
