open Framework_db
module P = Postgres
module W = P.Work
module Q = Query
let get = function Ok x -> x | Error e -> Alcotest.fail (Error.message e)
let ( let* ) = Result.bind
let service pool f = P.Unit_of_work.run (P.unit_of_work pool) (fun work -> W.with_access ~pool work f)
let i64 = Sql_type.int64
let typ = Sql_type.scalar
let fixture = Q.table "lock_state"
let id = Q.column fixture "id" i64
let owner = Q.column fixture "owner" i64
let active = Q.column fixture "active" Sql_type.bool
let state = Q.pair (Q.field owner) (Q.field active)
let lock_state = Q.lock_key (Q.Key.identity id) state
let change = Q.update fixture ~params:(Sql_type.pair (typ i64) (typ Sql_type.bool))
  [Q.set owner (Q.left (Q.param i64)); Q.set active (Q.right (typ i64) (Q.param Sql_type.bool))]
  ~where:Q.all
let setup admin =
  admin "SET ROLE framework_migrator; CREATE TABLE IF NOT EXISTS lock_state(id bigint PRIMARY KEY, owner bigint, active boolean); INSERT INTO lock_state VALUES (1, 10, true) ON CONFLICT (id) DO UPDATE SET owner = 10, active = true; GRANT SELECT, UPDATE ON public.lock_state TO framework_app"
let committed_state ~admin ~observe:_ ~blocked pool =
  setup admin;
  let ready, signal = Eio.Promise.create () in
  let writer, reader = Eio.Fiber.pair
    (fun () -> P.use pool (fun s -> P.transaction s (fun () ->
       let* _ = P.exec s change (20L, false) in
       Eio.Promise.resolve signal ();
       blocked "query LIKE '%WHERE \"id\" = $1 LIMIT 2 FOR UPDATE'";
       Ok ())))
    (fun () -> Eio.Promise.await ready;
      service pool (fun a ->
        W.lock a lock_state 1L)) in
  get writer;
  Alcotest.(check (option (pair int64 bool))) "latest committed owner and status" (Some (20L, false)) (get reader);
  Ok ()

let clock_sql = "pg_catalog.floor(EXTRACT(EPOCH FROM pg_catalog.clock_timestamp()) * 1000)::bigint"
let clock_wait ~admin ~observe ~blocked pool =
  setup admin;
  let held, hold = Eio.Promise.create () and deadline, notify = Eio.Promise.create () in
  let writer, reader = Eio.Fiber.pair
    (fun () -> P.use pool (fun s -> P.transaction s (fun () ->
      let* _ = P.exec s change (10L, true) in
      Eio.Promise.resolve hold ();
      let expires = Eio.Promise.await deadline in
      blocked "upper(query) LIKE '%LIMIT 2 FOR UPDATE'";
      let rec wait () =
        if Int64.of_string (observe ("SELECT " ^ clock_sql)) < expires then (Eio.Fiber.yield (); wait ()) in
      wait ();
      Ok ())))
    (fun () -> Eio.Promise.await held;
      service pool (fun a ->
        let expires = Int64.add (Int64.of_string (observe ("SELECT " ^ clock_sql))) 20L in
        Eio.Promise.resolve notify expires;
        let* _ = W.lock a lock_state 1L in
        let* moment = W.wall_now a in
        Ok (Db_time.to_epoch_ms moment >= expires))) in
  get writer;
  Alcotest.(check bool) "sample after the blocked statement reaches deadline" true (get reader);
  Ok ()

let expect_error expected = function
  | Error actual -> Alcotest.(check string) "operational error" (Error.message expected) (Error.message actual)
  | Ok _ -> Alcotest.fail "expected operational error"

(* Test-owned repository. Its input is an already established owner identity.
   The resource write predicates on both the requested ID and the checked owner. *)
module Owned = struct
  let parent = Q.table "lock_parents"
  let parent_id = Q.column parent "id" i64
  let enabled = Q.column parent "enabled" Sql_type.bool
  let parent_lock = Q.lock_key (Q.Key.identity parent_id) (Q.field enabled)
  let child = Q.table "lock_children"
  let child_id = Q.column child "id" i64
  let owner = Q.column child "owner" i64
  let opened = Q.column child "opened" Db_time.scalar
  let floor = Q.column child "floor" Db_time.scalar
  let changed = Q.column child "changed" Sql_type.bool
  let child_lock = Q.lock_key (Q.Key.identity child_id)
      (Q.pair (Q.field owner) (Q.pair (Q.field opened) (Q.field floor)))
  let write =
    let flag = typ Sql_type.bool and num = typ i64 in
    Q.update child ~params:(Sql_type.pair flag (Sql_type.pair num num))
      [Q.set changed (Q.left (Q.param Sql_type.bool))]
      ~where:(Q.and_ (Q.equal child_id (Q.right flag (Q.left (Q.param i64))))
                     (Q.equal owner (Q.right flag (Q.right num (Q.param i64)))))
  let eligible ~floor ~opened ~span now =
    if Db_time.compare now floor < 0 || Db_time.compare now opened < 0 then Error Error.Invalid_data
    else let* expires = Db_time.add opened span in Ok (Db_time.compare now expires < 0)
  let mark pool ~principal ~resource ~span = service pool (fun a ->
    let* parent = W.lock a parent_lock principal in
    match parent with
    | None | Some false -> Ok false
    | Some true ->
        let* child = W.lock a child_lock resource in
        match child with
        | Some (owner, (opened, floor)) when owner = principal ->
            let* now = W.wall_now a in
            let* allowed = eligible ~floor ~opened ~span now in
            if not allowed then Ok false else
            let* count = W.exec a write (true, (resource, principal)) in
            if count = 1 then Ok true else Error Error.Invalid_data
        | None | Some _ -> Ok false)
end

let setup_owned admin =
  admin ("SET ROLE framework_migrator; CREATE TABLE IF NOT EXISTS lock_parents(id bigint PRIMARY KEY, enabled boolean NOT NULL); \
    CREATE TABLE IF NOT EXISTS lock_children(id bigint PRIMARY KEY, owner bigint NOT NULL REFERENCES lock_parents(id) \
    ON DELETE RESTRICT ON UPDATE RESTRICT NOT DEFERRABLE, opened bigint NOT NULL, floor bigint NOT NULL, changed boolean NOT NULL); \
    CREATE INDEX IF NOT EXISTS lock_children_owner ON lock_children(owner); \
    INSERT INTO lock_parents VALUES (1,true),(2,true),(3,false) ON CONFLICT (id) DO NOTHING; \
    INSERT INTO lock_children SELECT id, owner, " ^ clock_sql ^ ", 0, false FROM (VALUES (1,1),(2,1),(3,2),(4,3)) AS v(id,owner) \
    ON CONFLICT (id) DO UPDATE SET owner=excluded.owner, opened=excluded.opened, floor=0, changed=false; \
    CREATE TABLE IF NOT EXISTS lock_write_calls(n integer); TRUNCATE lock_write_calls; INSERT INTO lock_write_calls VALUES (0); \
    GRANT SELECT, UPDATE (enabled) ON public.lock_parents TO framework_app; \
    GRANT SELECT, DELETE, UPDATE (owner, opened, floor, changed) ON public.lock_children TO framework_app; \
    GRANT SELECT, UPDATE (n) ON public.lock_write_calls TO framework_app; \
    CREATE OR REPLACE FUNCTION lock_count_write() RETURNS trigger LANGUAGE plpgsql AS $$BEGIN UPDATE public.lock_write_calls SET n=n+1; RETURN NULL; END$$; \
    CREATE OR REPLACE TRIGGER lock_write_witness AFTER UPDATE OF changed ON lock_children FOR EACH STATEMENT EXECUTE FUNCTION lock_count_write()")

let check_write_calls observe expected =
  Alcotest.(check string) "committed protected UPDATE statements" (string_of_int expected)
    (observe "SELECT n FROM lock_write_calls")

let ownership ~admin ~observe ~blocked:_ pool =
  setup_owned admin;
  let instant t = get (Db_time.of_epoch_ms t) in
  let span = get (Db_time.span_ms 20L) in
  let eligible t = Owned.eligible ~opened:(instant 100L) ~floor:(instant 100L) ~span (instant t) in
  List.iter (fun (t, expected) -> Alcotest.(check bool) "deadline boundary" expected (get (eligible t)))
    [100L,true; 119L,true; 120L,false; 121L,false];
  expect_error Error.Invalid_data (eligible 99L);
  expect_error Error.Invalid_data (Owned.eligible ~opened:(instant 100L)
    ~floor:(instant 0L) ~span (instant 99L));
  let latest = instant 253402300799999L in
  expect_error Error.Invalid_data (Owned.eligible ~opened:latest ~floor:(instant 0L) ~span latest);
  let mark principal resource = Owned.mark pool ~principal ~resource ~span:(get (Db_time.span_ms 60000L)) in
  let writes () = observe "SELECT count(*) FROM lock_children WHERE changed" in
  List.iter (fun (principal, resource) ->
    Alcotest.(check bool) "indistinguishable denial" false (get (mark principal resource)))
    [1L,99L; 1L,3L; 99L,1L; 3L,4L];
  admin "UPDATE lock_children SET floor=253402300799999 WHERE id=1";
  expect_error Error.Invalid_data (mark 1L 1L);
  admin "UPDATE lock_children SET opened=253402300000000, floor=0 WHERE id=1";
  expect_error Error.Invalid_data (mark 1L 1L);
  Alcotest.(check string) "no denied writes" "0" (writes ());
  check_write_calls observe 0;
  Alcotest.(check bool) "owner update" true (get (mark 1L 2L));
  Alcotest.(check string) "only the requested resource changed" "2"
    (observe "SELECT id FROM lock_children WHERE changed");
  check_write_calls observe 1;
  Ok ()

let at_key table column id =
  Q.update table ~params:(Sql_type.pair (typ (Q.Adapter.column_scalar column)) (typ i64))
    [Q.set column (Q.left (Q.param (Q.Adapter.column_scalar column)))]
    ~where:(Q.equal id (Q.right (typ (Q.Adapter.column_scalar column)) (Q.param i64)))

let final_child_wait ~transfer ~admin ~observe ~blocked pool =
  setup_owned admin;
  let held, hold = Eio.Promise.create () in
  let span = get (Db_time.span_ms (if transfer then 60000L else 40L)) in
  let writer, reader = Eio.Fiber.pair
    (fun () -> service pool (fun a ->
      let* _ = W.lock a Owned.child_lock 1L in
      Eio.Promise.resolve hold ();
      blocked "query LIKE '%FROM \"public\".\"lock_children\" WHERE \"id\" = $1 LIMIT 2 FOR UPDATE'";
      (* Establish the deadline after the reader is already waiting on its final lock.
         The final sample must classify this as expiry after the updated opening. *)
      if transfer then
        let* _ = W.exec a (at_key Owned.child Owned.owner Owned.child_id) (2L, 1L) in Ok ()
      else
      let begin_ms = Int64.of_string (observe ("SELECT " ^ clock_sql)) in
      let opened = get (Db_time.of_epoch_ms begin_ms) in
      let* _ = W.exec a (at_key Owned.child Owned.opened Owned.child_id) (opened, 1L) in
      let deadline = Db_time.to_epoch_ms (get (Db_time.add opened span)) in
      let rec wait () =
        if Int64.of_string (observe ("SELECT " ^ clock_sql)) < deadline then (Eio.Fiber.yield (); wait ()) in
      wait (); Ok ()))
    (fun () -> Eio.Promise.await held; Owned.mark pool ~principal:1L ~resource:1L ~span) in
  get writer;
  Alcotest.(check bool) "final locked state denies" false (get reader);
  check_write_calls observe 0;
  Alcotest.(check string) "no protected write" "0" (observe "SELECT count(*) FROM lock_children WHERE changed");
  Ok ()

let key_release ~admin ~observe:_ ~blocked pool =
  setup_owned admin;
  let remove = Q.delete Owned.child ~params:(typ i64) ~where:(Q.equal Owned.child_id (Q.param i64)) in
  let held, hold = Eio.Promise.create () in
  let writer, reader = Eio.Fiber.pair
    (fun () -> service pool (fun a ->
      let* held_row = W.lock a Owned.child_lock 1L in
      Alcotest.(check bool) "holder has first key" true (Option.is_some held_row);
      Eio.Promise.resolve hold ();
      blocked "query LIKE '%FROM \"public\".\"lock_children\"%FOR UPDATE'";
      (* A third transaction must finish while the first key is still held. *)
      let* second = P.use pool (fun s -> P.transaction s (fun () ->
        P.exec s (at_key Owned.child Owned.changed Owned.child_id) (true, 2L))) in
      Alcotest.(check int) "independent key progressed" 1 second;
      W.exec a remove 1L))
    (fun () -> Eio.Promise.await held; service pool (fun a -> W.lock a Owned.child_lock 1L)) in
  Alcotest.(check int) "holder committed deletion" 1 (get writer);
  Alcotest.(check bool) "deleted during wait" true (Option.is_none (get reader));
  Ok ()

let inconsistent ~admin ~observe ~blocked:_ pool =
  admin "SET ROLE framework_migrator; CREATE TABLE lock_inconsistent(id bigint, moment bigint); \
         INSERT INTO lock_inconsistent VALUES(1,0),(1,0),(2,-1),(3,0); \
         GRANT SELECT, UPDATE (moment) ON public.lock_inconsistent TO framework_app";
  let table = Q.table "lock_inconsistent" in
  let key = Q.column table "id" i64 and moment = Q.column table "moment" Db_time.scalar in
  let descriptor = Q.lock_key (Q.Key.unique key) (Q.field moment) in
  let change = at_key table moment key in
  List.iter (fun bad ->
    let result = service pool (fun a ->
      let* empty = W.lock a descriptor 999L in
      Alcotest.(check bool) "missing exact key" true (Option.is_none empty);
      let* _ = W.exec a change (get (Db_time.of_epoch_ms 100L), 3L) in
      expect_error Error.Invalid_data (W.lock a descriptor bad);
      Ok ()) in
    expect_error Error.Rollback_only result;
    Alcotest.(check string) "preceding write rolled back" "0" (observe "SELECT moment FROM lock_inconsistent WHERE id=3");
    let valid = get (service pool (fun a -> W.lock a descriptor 3L)) in
    Alcotest.(check (option int64)) "healthy checkout" (Some 0L) (Option.map Db_time.to_epoch_ms valid)) [1L;2L];
  Ok ()

let insert_race ~admin ~observe ~blocked pool =
  admin "SET ROLE framework_migrator; CREATE TABLE lock_first(id bigint NOT NULL UNIQUE, marker bigint NOT NULL UNIQUE); \
    GRANT SELECT, INSERT, UPDATE (marker) ON public.lock_first TO framework_app";
  let table = Q.table "lock_first" in
  let key = Q.column table "id" i64 and marker = Q.column table "marker" i64 in
  let unique = Q.Key.unique key in
  let descriptor = Q.lock_key unique (Q.field marker) in
  let insert = Q.insert_if_absent table ~conflict:unique ~params:(Sql_type.pair (typ i64) (typ i64))
      [Q.set key (Q.left (Q.param i64)); Q.set marker (Q.right (typ i64) (Q.param i64))] ~returning:(Q.field marker) in
  let first, signal = Eio.Promise.create () and absent, notify = Eio.Promise.create () in
  let missing a =
    let* initial = W.lock a descriptor 1L in
    Alcotest.(check (option int64)) "no initial row" None initial; Ok () in
  let winner, loser = Eio.Fiber.pair
    (fun () -> service pool (fun a ->
      let* () = missing a in
      Eio.Promise.await absent;
      let* won = W.find_opt a insert (1L,10L) in
      Eio.Promise.resolve signal ();
      blocked "query LIKE 'INSERT INTO \"public\".\"lock_first\"%DO NOTHING%'";
      Ok won))
    (fun () -> service pool (fun a ->
      let* () = missing a in
      Eio.Promise.resolve notify (); Eio.Promise.await first;
      let* lost = W.find_opt a insert (1L,20L) in
      Alcotest.(check (option int64)) "targeted no-op" None lost;
      let* seen = W.lock a descriptor 1L in
      let* _ = W.find_opt a insert (2L,20L) in
      Ok seen)) in
  Alcotest.(check (option int64)) "unique winner" (Some 10L) (get winner);
  Alcotest.(check (option int64)) "fresh statement sees winner" (Some 10L) (get loser);
  expect_error Error.Rollback_only (service pool (fun a ->
    let* _ = W.find_opt a insert (3L,30L) in
    expect_error Error.Conflict (W.find_opt a insert (4L,10L));
    Ok ()));
  Alcotest.(check string) "loser can commit and unrelated conflict rolls back" "1,2"
    (observe "SELECT string_agg(id::text, ',' ORDER BY id) FROM lock_first");
  Ok ()

let access_failures ~admin ~observe ~blocked pool =
  setup_owned admin;
  let first_child = Q.first_available ~table:Owned.child ~params:(typ i64)
      (Q.field Owned.child_id) ~where:(Q.equal Owned.owner (Q.param i64))
      ~order_by:[Q.asc Owned.child_id] in
  let probes a =
    expect_error Error.Closed (W.lock a Owned.child_lock 99L);
    expect_error Error.Closed (W.take_first a first_child 1L);
    expect_error Error.Closed (W.wall_now a) in
  let escaped = get (service pool (fun a -> Ok a)) in
  let* () = P.Unit_of_work.run (P.unit_of_work pool) (fun work ->
    let* ended_join = W.with_access ~pool work (fun a -> Ok a) in
    W.with_access ~pool work (fun a ->
      probes escaped;
      probes ended_join;
      Domain.join (Domain.spawn (fun () -> probes a));
      let* _ = W.wall_now a in
      Alcotest.(check string) "fixed database clock statement" ("SELECT " ^ clock_sql)
        (observe "SELECT query FROM pg_stat_activity WHERE application_name='framework_runtime' AND state='idle in transaction'");
      Ok ())) in
  let held, signal = Eio.Promise.create () and done_, finish = Eio.Promise.create () in
  let holder, contender = Eio.Fiber.pair
    (fun () -> service pool (fun a ->
      let* _ = W.lock a Owned.child_lock 1L in
      Eio.Promise.resolve signal ();
      Eio.Promise.await done_;
      Ok ()))
    (fun () -> Eio.Promise.await held;
      Fun.protect ~finally:(fun () -> Eio.Promise.resolve finish ()) (fun () ->
        let propagated = ref false in
        let stopped = Eio.Fiber.first
          (fun () ->
            (try
               ignore (service pool (fun a ->
                 let* _ = W.exec a Owned.write (true, (2L,1L)) in
                 W.lock a Owned.child_lock 1L))
             with Eio.Cancel.Cancelled _ as exn -> propagated := true; raise exn);
            false)
          (fun () -> blocked "query LIKE '%FROM \"public\".\"lock_children\"%FOR UPDATE'"; true) in
        Alcotest.(check bool) "blocked lock cancellation propagates" true (stopped && !propagated);
        Ok ())) in
  get holder; get contender;
  let* () = P.use pool (fun s -> P.transaction s (fun () ->
    let* _ = P.exec s (at_key Owned.child Owned.floor Owned.child_id) (get (Db_time.of_epoch_ms 0L), 1L) in
    let timed_out = service pool (fun a ->
      let* _ = W.exec a Owned.write (true, (2L,1L)) in
      expect_error Error.Timeout (W.lock a Owned.child_lock 1L);
      Ok ()) in
    expect_error Error.Rollback_only timed_out; Ok ())) in
  let write_count () = observe "SELECT count(*) FROM lock_children WHERE changed" in
  Alcotest.(check string) "cancelled partial write rolled back" "0" (write_count ());
  let failed = service pool (fun a ->
    let* _ = W.exec a Owned.write (true, (2L,1L)) in
    Alcotest.(check string) "terminated only the fixture's active work backend" "t"
      (observe "SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE application_name='framework_runtime' AND state='idle in transaction'");
    expect_error Error.Database (W.wall_now a); Ok ()) in
  expect_error Error.Rollback_only failed;
  Alcotest.(check string) "clock failure rolled back" "0" (write_count ());
  let* _ = service pool W.wall_now in Ok ()

let available_rows ~admin ~observe:_ ~blocked:_ pool =
  admin "SET ROLE framework_migrator; CREATE TABLE available_rows(id bigint PRIMARY KEY, active boolean NOT NULL); INSERT INTO available_rows VALUES (1,true),(2,true),(3,false); GRANT SELECT,UPDATE(active) ON available_rows TO framework_app";
  let table = Q.table "available_rows" in
  let id = Q.column table "id" i64 and active = Q.column table "active" Sql_type.bool in
  let descriptor = Q.first_available ~table ~params:(typ Sql_type.bool) (Q.field id)
      ~where:(Q.equal active (Q.param Sql_type.bool)) ~order_by:[Q.asc id] in
  let check label expected access =
    Alcotest.(check (option int64)) label expected (get (W.take_first access descriptor true)) in
  let first, signal_first = Eio.Promise.create () in
  let second, signal_second = Eio.Promise.create () in
  let release, signal_release = Eio.Promise.create () in
  Eio.Fiber.all [
    (fun () -> get (service pool (fun a ->
       check "first eligible" (Some 1L) a;
       Eio.Promise.resolve signal_first (); Eio.Promise.await release; Ok ())));
    (fun () -> Eio.Promise.await first; get (service pool (fun a ->
       check "skips another worker's lock" (Some 2L) a;
       Eio.Promise.resolve signal_second (); Eio.Promise.await release; Ok ())));
    (fun () -> Eio.Promise.await second; get (service pool (fun a ->
       check "all eligible rows locked" None a; Ok ())); Eio.Promise.resolve signal_release ())
  ];
  expect_error Error.Invalid_data (service pool (fun a ->
    check "first eligible again after commit" (Some 1L) a;
    Error Error.Invalid_data));
  service pool (fun a -> check "first eligible again after rollback" (Some 1L) a; Ok ())
