open Framework_db
module Pg = Postgres
module R = Pg.Read_router
module Q = Query
let ( let* ) = Result.bind
let checked = function Ok x -> x | Error _ -> failwith "unexpected routing rejection"
let equal label expected actual = if expected <> actual then failwith label

let facts = Q.table "route_fixture_facts"
let id = Q.column facts "id" Sql_type.int64
let find table column = Q.Read.find table ~params:(Sql_type.scalar Sql_type.int64)
    (Q.field column) ~where:(Q.equal column (Q.param Sql_type.int64))
let by_id = find facts id
let all = Q.Read.select facts ~params:Sql_type.unit (Q.field id) ~where:Q.all ~order_by:[Q.asc id] ~limit:8
let groups = Q.Read.group_count facts ~params:Sql_type.unit ~by:(Q.field id) ~where:Q.all ~limit:8
let distinct_ids = Q.Read.count_column facts ~params:Sql_type.unit ~column:id ~distinct:true ~where:Q.all
let count = Q.Read.count facts ~params:Sql_type.unit ~where:Q.all
let maximum = Q.Read.extreme facts ~params:Sql_type.unit ~column:id ~which:Maximum ~where:Q.all
let total, average =
  let column = Q.Integer.required Int64 id in
  let params = Sql_type.scalar Sql_type.int64 in
  let where = Q.compare_value id Q.Ge (Q.param Sql_type.int64) in
  Q.Read.sum facts ~params ~column ~where, Q.Read.avg facts ~params ~column ~where
let decimal = Result.map (Option.map Q.Decimal.to_string)
let exists = Q.Read.exists facts ~params:(Sql_type.scalar Sql_type.int64)
    ~where:(Q.equal id (Q.param Sql_type.int64))
let guard_probe =
  let table = Q.table "route_guard_probe" in find table (Q.column table "id" Sql_type.int64)
let union right_name =
  let branch table = Q.Read.branch table (Q.field (Q.column table "id" Sql_type.int64))
    ~where:Q.all ~order_by:[] ~limit:4 in
  Q.Read.union ~params:Sql_type.unit ~order_by:[Q.Read.Asc 1] ~limit:8
    [branch facts;branch (Q.table right_name)]
let routed_union = union "route_guard_probe"
let forbidden_union = union "route_hidden_probe"
let without_related relation =
  Q.Read.select_related ~presence:Absent ~outer:id ~inner:(Q.column (Q.table relation) "id" Sql_type.int64)
    ~params:Sql_type.unit (Q.field id) ~where:Q.all ~inner_where:Q.all ~order_by:[Q.asc id] ~limit:8
let joined relation =
  let right = Q.column (Q.table relation) "id" Sql_type.int64 in
  Q.Read.left_join ~params:Sql_type.unit ~left_on:id ~right_on:right
    (Q.field id) (Q.field right) ~left_where:Q.all ~right_where:Q.all
    ~order_by:[Q.Read.Left (Q.asc id)] ~limit:8
let transaction_state =
  let table = Q.table "route_tx_status" in
  let read_only = Q.column table "read_only" Sql_type.bool in
  let in_recovery = Q.column table "in_recovery" Sql_type.bool in
  Q.Read.find table ~params:Sql_type.unit (Q.pair (Q.field read_only) (Q.field in_recovery)) ~where:Q.all

let insert = Q.insert facts ~params:(Sql_type.scalar Sql_type.int64) [Q.set id (Q.param Sql_type.int64)]
    ~returning:(Q.field id)
let config ~user variable = checked (Pg.Config.local_runtime ~user ~uri:(Sys.getenv variable) ())
let fresh r = checked (R.find_opt r by_id 2L)
let may_lag r = R.find_opt ~consistency:R.May_lag r by_id 2L

let fence_table = Q.table "route_fence_marker"
let fence_id = Q.column fence_table "id" Sql_type.int64
let fence_find = find fence_table fence_id
let fence_insert = Q.insert fence_table ~params:(Sql_type.scalar Sql_type.int64)
    [Q.set fence_id (Q.param Sql_type.int64)] ~returning:(Q.field fence_id)
let unsigned_fixture =
  let table = Q.table "route_fence_unsigned" in
  let high = Q.column table "high_bit" Sql_type.int64 in
  let largest = Q.column table "max_bits" Sql_type.int64 in
  Q.Read.find table ~params:Sql_type.unit
    (Q.pair (Q.field high) (Q.field largest)) ~where:Q.all

let fenced ?(reject_cleanup=false) ~stdenv r f =
  let writer = config ~user:"framework_app" "FRAMEWORK_TEST_FENCE_WRITER" in
  checked (Pg.with_pool ~stdenv writer (fun pool ->
    let writer : R.source = {use = (fun run ->
      match Pg.use pool run with
      | Ok _ when reject_cleanup -> Error Error.Closed
      | result -> result)} in
    let route = checked (R.approve_fences r ~writer
      ~system_identifier:(Sys.getenv "FRAMEWORK_TEST_FENCE_SYSTEM")
      ~timeline:(Int64.of_string (Sys.getenv "FRAMEWORK_TEST_FENCE_TIMELINE"))) in
    f route; Ok ()))

let run ~stdenv r mode = match mode with
  | "fence_other_database" ->
      fenced ~stdenv r (fun route ->
        let fence = match checked (R.write_fenced route (fun session -> Pg.find session fence_insert 6L)) with
          | R.Fenced (6L, fence) -> fence
          | _ -> failwith "expected confirmed database fence" in
        print_endline "database-fence-written";
        equal "catch-up handshake" "caught-up" (read_line ());
        (match R.find_opt_after route fence fence_find 6L with
         | Ok (Some 6L) -> failwith "fence served the unrelated database's decoy row"
         | found -> equal "unrelated database lookup refused" (Error R.Fence_refused) found);
        let count = Q.Read.count fence_table ~params:Sql_type.unit ~where:Q.all in
        equal "unrelated database scalar refused" (Error R.Fence_refused) (R.find_after route fence count ());
        let rows = Q.Read.select fence_table ~params:Sql_type.unit (Q.field fence_id)
          ~where:Q.all ~order_by:[Q.asc fence_id] ~limit:8 in
        equal "unrelated database collection refused" (Error R.Fence_refused) (R.collect_after route fence rows ()))
  | "fence_database_rename" ->
      let choose_standby = ref "FRAMEWORK_TEST_ROUTE_STANDBY" in
      let source ~user choose_variable : R.source = {use = (fun f ->
        Pg.with_connection ~stdenv (config ~user (choose_variable ())) f)} in
      let primary = source ~user:"route_primary_reader" (fun () -> "FRAMEWORK_TEST_ROUTE_PRIMARY") in
      let standby = source ~user:"route_standby_reader" (fun () -> !choose_standby) in
      let writer = source ~user:"framework_app" (fun () -> "FRAMEWORK_TEST_FENCE_WRITER") in
      let route = checked (R.approve_fences (R.create_with_sources ~primary ~standby) ~writer
        ~system_identifier:(Sys.getenv "FRAMEWORK_TEST_FENCE_SYSTEM")
        ~timeline:(Int64.of_string (Sys.getenv "FRAMEWORK_TEST_FENCE_TIMELINE"))) in
      let fence = match checked (R.write_fenced route (fun session -> Pg.find session fence_insert 7L)) with
        | R.Fenced (7L, fence) -> fence
        | _ -> failwith "expected fence before database rename" in
      print_endline "database-fence-written";
      equal "rename handshake" "renamed" (read_line ());
      choose_standby := "FRAMEWORK_TEST_ROUTE_RENAMED";
      equal "database rename preserved the fenced identity" (Ok (Some 7L))
        (R.find_opt_after route fence fence_find 7L)
  | "fence_unsigned" ->
      let unused : R.source = {use = (fun _ -> failwith "approval opened a connection")} in
      let high = "9223372036854775808" and max = "18446744073709551615" in
      let approve system_identifier = R.approve_fences r ~writer:unused ~system_identifier ~timeline:0xffff_ffffL in
      ignore (checked (approve high));
      ignore (checked (approve max));
      equal "unsigned decimal overflow" (Error Error.Invalid_config) (approve "18446744073709551616");
      equal "noncanonical identifier" (Error Error.Invalid_config) (approve "01");
      equal "PostgreSQL bigint carries the unsigned control-ID bit pattern"
        (Ok (Some (Int64.of_string ("0u" ^ high), Int64.of_string ("0u" ^ max))))
        (R.find_opt r unsigned_fixture ())
  | "fence" ->
      fenced ~stdenv r (fun route ->
        let fence = match checked (R.write_fenced route (fun session -> Pg.find session fence_insert 1L)) with
          | R.Fenced (1L, fence) -> fence
          | _ -> failwith "expected a confirmed write and fence" in
        fenced ~stdenv r (fun other ->
          equal "another approval cannot use the retained fence" (Error R.Fence_refused)
            (R.find_opt_after other fence fence_find 1L));
        equal "lag refused" (Error R.Fence_lag) (R.find_opt_after route fence fence_find 1L);
        print_endline "fence-paused";
        equal "resume handshake" "resumed" (read_line ());
        equal "replayed fence read" (Ok (Some 1L)) (R.find_opt_after route fence fence_find 1L);
        print_endline "fence-replayed";
        equal "promotion handshake" "promoted" (read_line ());
        equal "promoted fence read refused" (Error (R.Read_failed Error.Invalid_config))
          (R.find_opt_after route fence fence_find 1L))
  | "fence_no_receipt" ->
      fenced ~stdenv r (fun route ->
        equal "post-commit observation failed without hiding committed value"
          (Ok (R.Committed_without_fence 2L))
          (R.write_fenced route (fun session -> Pg.find session fence_insert 2L)))
  | "fence_cleanup" ->
      fenced ~reject_cleanup:true ~stdenv r (fun route ->
        equal "writer-source cleanup failure cannot hide a confirmed write"
          (Ok (R.Committed_without_fence 5L))
          (R.write_fenced route (fun session -> Pg.find session fence_insert 5L)))
  | "fence_unknown" ->
      fenced ~stdenv r (fun route ->
        equal "uncertain commit cannot return a fence" (Error Error.Commit_unknown)
          (R.write_fenced route (fun session -> Pg.find session fence_insert 3L)))
  | "fence_wrong_writer" ->
      fenced ~stdenv r (fun route ->
        equal "wrong lineage refused before writer invocation" (Error Error.Invalid_config)
          (R.write_fenced route (fun _ -> failwith "writer invoked on wrong identity")))
  | "fence_callback_rollback" ->
      fenced ~stdenv r (fun route ->
        equal "typed callback rejection rolls back and cannot mint a fence" (Error Error.Conflict)
          (R.write_fenced route (fun session ->
             let* _ = Pg.find session fence_insert 4L in Error Error.Conflict)))

  | "paused" ->
      let writer = config ~user:"framework_app" "FRAMEWORK_TEST_APP_URI" in
      checked (Pg.with_pool ~stdenv writer (fun pool ->
        let* inserted = Pg.Unit_of_work.run (Pg.unit_of_work pool) (fun work ->
          Pg.Work.with_access ~pool work (fun a -> Pg.Work.find a insert 2L)) in
        equal "confirmed write" 2L inserted;
        equal "default read immediately after commit" (Some 2L) (fresh r);
        equal "fresh groups" (Ok [1L,1L; 2L,1L]) (R.collect r groups ());
        equal "paused groups" (Ok [1L,1L]) (R.collect ~consistency:R.May_lag r groups ());
        equal "primary distinct ids" (Ok 2L) (R.find r distinct_ids ());
        equal "paused standby distinct ids" (Ok 1L) (R.find ~consistency:R.May_lag r distinct_ids ());
        equal "fresh aggregate" (Ok 2L) (R.find r count ());
        equal "paused aggregate" (Ok 1L) (R.find ~consistency:R.May_lag r count ());
        equal "primary exact total" (Ok (Some "3")) (decimal (R.find r total 1L));
        equal "paused exact total" (Ok (Some "1")) (decimal (R.find ~consistency:R.May_lag r total 1L));
        equal "primary exact average" (Ok (Some "1.5")) (decimal (R.find r average 1L));
        equal "paused filtered average stays empty" (Ok None) (decimal (R.find ~consistency:R.May_lag r average 2L));
        let related = without_related "route_guard_probe" in
        let forbidden = without_related "route_hidden_probe" in
        equal "primary correlated absence" (Ok [1L;2L]) (R.collect r related ());
        equal "standby correlated absence" (Ok [1L]) (R.collect ~consistency:R.May_lag r related ());
        equal "primary inner grant" (Error Error.Database) (R.collect r forbidden ());
        equal "standby inner grant" (Error Error.Database) (R.collect ~consistency:R.May_lag r forbidden ());
        equal "primary cross-table union" (Ok [1L;2L;9L]) (R.collect r routed_union ());
        equal "paused standby cross-table union" (Ok [1L;9L]) (R.collect ~consistency:R.May_lag r routed_union ());
        equal "router enforces second source grant" (Error Error.Database) (R.collect r forbidden_union ());
        equal "standby enforces second source grant" (Error Error.Database)
          (R.collect ~consistency:R.May_lag r forbidden_union ());
        let permitted = joined "route_guard_probe" in
        let forbidden = joined "route_hidden_probe" in
        equal "primary left join" (Ok [1L,None;2L,None]) (R.collect r permitted ());
        equal "standby left join" (Ok [1L,None]) (R.collect ~consistency:R.May_lag r permitted ());
        equal "primary right relation grant" (Error Error.Database) (R.collect r forbidden ());
        equal "standby right relation grant" (Error Error.Database)
          (R.collect ~consistency:R.May_lag r forbidden ());
        equal "primary maximum" (Ok (Some 2L)) (R.find r maximum ());
        equal "paused maximum" (Ok (Some 1L)) (R.find ~consistency:R.May_lag r maximum ());
        equal "fresh existence" (Ok true) (R.find r exists 2L);
        equal "paused existence" (Ok false) (R.find ~consistency:R.May_lag r exists 2L);
        let keys = Q.Keyset.select ~params:Sql_type.unit (Q.field id) ~where:Q.all
          ~sort:id ~tie:(Q.Key.identity id) ~direction:Ascending ~size:1 in
        let home = checked (R.navigate r keys ()) in
        let cursor = Option.get home.following in
        let stale = checked (R.navigate ~consistency:R.May_lag ~cursor r keys ()) in
        equal "paused navigation does not fall back" ([],None,None) (stale.rows,stale.previous,stale.following);
        let latest = checked (R.navigate ~cursor r keys ()) in
        let previous = checked (R.navigate ~consistency:R.May_lag ~cursor:(Option.get latest.previous) r keys ()) in
        equal "backward seek on paused standby" ([1L],None) (previous.rows,previous.previous);
        let layout = Q.Pagination.select ~params:Sql_type.unit (Q.field id) ~where:Q.all
          ~sort:id ~tie:(Q.Key.identity id) ~direction:Ascending in
        let req = checked (Q.Pagination.request ~page:1 ~per_page:1) in
        let primary = checked (R.paginate r layout () req) in
        let replica = checked (R.paginate ~consistency:R.May_lag r layout () req) in
        equal "total follows selected endpoint" (2L,1L) (primary.total,replica.total);
        let simple = checked (R.simple_paginate ~consistency:R.May_lag r layout () req) in
        equal "simple page observes paused replay" ([1L],None) (simple.items,simple.next_page);
        equal "paused replay sees previous rows" [1L] (checked (R.collect ~consistency:R.May_lag r all ()));
        equal "absent standby row has no fallback" (Ok None) (may_lag r);
        equal "default collection" [1L;2L] (checked (R.collect r all ())); Ok ()))
  | "caught_up" ->
      equal "replayed groups" (Ok [1L,1L; 2L,1L]) (R.collect ~consistency:R.May_lag r groups ());
      equal "replayed aggregate" (Ok 2L) (R.find ~consistency:R.May_lag r count ());
      equal "replayed maximum" (Ok (Some 2L)) (R.find ~consistency:R.May_lag r maximum ());
      equal "replayed exact average" (Ok (Some "1.5")) (decimal (R.find ~consistency:R.May_lag r average 1L));
      equal "replayed existence" (Ok true) (R.find ~consistency:R.May_lag r exists 2L);
      let pages = Q.Keyset.select ~params:Sql_type.unit (Q.field id) ~where:Q.all
        ~sort:id ~tie:(Q.Key.identity id) ~direction:Ascending ~size:1 in
      let first = checked (R.page r pages ()) in
      equal "primary first page" [1L] first.items;
      let last = checked (R.page ~consistency:R.May_lag ~after:(Option.get first.next) r pages ()) in
      equal "same router continues on caught-up replica" ([2L],None) (last.items,last.next);
      equal "read-only transaction on writable primary" (Ok (Some (true,false)))
        (R.find_opt r transaction_state ());
      equal "read-only transaction on standby" (Ok (Some (true,true)))
        (R.find_opt ~consistency:R.May_lag r transaction_state ());
      equal "standby caught up" (Ok (Some 2L)) (may_lag r);
      equal "primary unchanged" [1L;2L] (checked (R.collect ~consistency:R.Fresh r all ()))
  | "swapped" ->
      equal "recovery primary refused" (Error Error.Invalid_config) (R.find_opt r guard_probe 1L);
      equal "writable standby refused" (Error Error.Invalid_config)
        (R.find_opt ~consistency:R.May_lag r guard_probe 1L)
  | "missing_primary" ->
      equal "explicit standby still independent" (Ok (Some 2L)) (may_lag r);
      equal "primary unavailable" true (Result.is_error (R.find_opt r by_id 2L))
  | "failed_standby" ->
      equal "primary healthy" (Some 2L) (fresh r);
      equal "standby error has no fallback" true (Result.is_error (may_lag r))
  | "promotion" ->
      equal "standby connected before promotion" (Ok (Some 2L)) (may_lag r);
      print_endline "connected";
      equal "promotion handshake" "promoted" (read_line ());
      equal "warm endpoint changed role" (Error Error.Invalid_config)
        (R.find_opt ~consistency:R.May_lag r guard_probe 1L)
  | "lost_ack" ->
      (match R.find_opt r by_id 2L with
       | Error Error.Database -> ()
       | Error Error.Commit_unknown -> failwith "read-only operation reported an unknown write commit"
       | _ -> failwith "unexpected unacknowledged read result")
  | _ -> failwith "unexpected fixture mode"

let () = Eio_main.run @@ fun env ->
  let stdenv = (env :> Caqti_eio.stdenv) in
  let primary = config ~user:"route_primary_reader" "FRAMEWORK_TEST_ROUTE_PRIMARY" in
  let standby = config ~user:"route_standby_reader" "FRAMEWORK_TEST_ROUTE_STANDBY" in
  checked (Pg.with_pool ~stdenv primary (fun primary -> Pg.with_pool ~stdenv standby (fun standby ->
    run ~stdenv (R.create ~primary ~standby) Sys.argv.(1); Ok ())));
  print_endline "verified"
