open Framework_db
module F = Framework_migrate.Factory
module S = Framework_migrate.Seed
let unwrap = function Ok x -> x | Error _ -> failwith "unexpected error"
let invalid f = match f () with exception Invalid_argument _ -> () | _ -> failwith "invalid declaration accepted"
let () =
  let factory = F.define (fun p -> Int64.to_int p.seed + p.index) in
  let transformed = F.state (( + ) 1) (F.state (( * ) 2) factory) in
  assert (F.make ~seed:4L ~count:3 transformed = Some [9;11;13]);
  assert (F.make ~seed:4L ~count:3 factory = Some [4;5;6]);
  assert (F.make ~seed:2147483648L ~count:0 factory = None);
  assert (F.make ~seed:2147483647L ~count:0 factory = Some []);
  let calls = ref 0 in
  let child parent = F.define (fun p -> incr calls; parent,p.seed,p.index) in
  assert (F.related ~seed:5L ~parents:[1;2] ~per_parent:max_int child = None && !calls = 0);
  assert (F.related ~seed:5L ~parents:[1;2] ~per_parent:128 child = None && !calls = 0);
  assert (F.related ~seed:5L ~parents:[1;2] ~per_parent:2 child =
    Some [1,[1,5L,0;1,5L,1];2,[2,5L,0;2,5L,1]]);
  let register name prepare = S.register ~name ~prepare in
  let empty = register "empty" (fun () -> Some (0,S.return ())) in
  invalid (fun () -> S.manifest [empty;empty]);
  invalid (fun () -> register "destructive;sql" (fun () -> None));
  let too_many = register "oversize" (fun () -> Some (257,S.return ())) in
  assert (S.prepare (S.manifest [too_many]) ~name:"oversize" () = Error S.Invalid_input);
  let table = Query.table "fixture_shelves" in
  let key_type = Sql_type.text ~max_bytes:80 () in
  let key = Query.column table "fixture_key" key_type and title = Query.column table "title" key_type in
  let archived = Query.column table "archived" Sql_type.bool in
  let id = Query.column table "id" Sql_type.int64 in
  let text = Sql_type.scalar key_type in
  let insert = Query.insert table ~params:(Sql_type.pair text (Sql_type.scalar Sql_type.bool))
    [Query.set key (Query.left (Query.param key_type)); Query.set title (Query.left (Query.param key_type));
     Query.set archived (Query.right text (Query.param Sql_type.bool))] ~returning:(Query.field id) in
  let calls = ref 0 in
  let action access =
    incr calls;
    Result.map (fun _ -> S.Inserted ()) (Postgres.Work.find access insert ("budget",false)) in
  let plan count actions =
    let entry = register "budget" (fun () -> Some (count,S.each actions (fun () -> S.row action))) in
    unwrap (S.prepare (S.manifest [entry]) ~name:"budget" ()) in
  let permission = unwrap (S.authorize ~force:false) in
  Eio_main.run (fun env ->
    let migration = unwrap (Postgres.Config.local_migration ~uri:(Sys.getenv "FIXTURE_CONFIG_CHECK") ()) in
    let directory = Sys.getenv "FIXTURE_CONFIG_CHECK_DIR" in
    Unix.chmod directory 0o755;
    Fun.protect ~finally:(fun () -> Unix.chmod directory 0o700) (fun () ->
      assert (Postgres.with_connection ~stdenv:(env :> Caqti_eio.stdenv) migration
        (fun _ -> failwith "unexpected connection") = Error Error.Invalid_config));
    let config = unwrap (Postgres.Config.local_runtime ~user:"framework_fixture"
      ~uri:(Sys.getenv "FRAMEWORK_FIXTURE_DATABASE_URL") ()) in
    unwrap (Postgres.with_pool ~stdenv:(env :> Caqti_eio.stdenv) config (fun pool ->
      Unix.putenv "FRAMEWORK_ENV" "production";
      assert (S.run permission ~pool (plan 1 [()]) = Error (S.Guard S.Production_guard));
      assert (!calls = 0);
      Unix.putenv "FRAMEWORK_ENV" "test";
      assert (S.run permission ~pool (plan 1 [();()]) = Error (S.Database Error.Invalid_data));
      assert (!calls = 1);
      assert (S.run permission ~pool (plan 2 [()]) = Error (S.Database Error.Invalid_data));
      assert (!calls = 2);
      let mixed = S.register ~name:"other" ~prepare:(fun () -> Some (1,S.row (fun _ -> Ok S.Different))) in
      let second = unwrap (S.prepare (S.manifest [mixed]) ~name:"other" ()) in
      let combined = unwrap (S.compose [plan 1 [()];second]) in
      assert (S.rows combined = 2);
      assert (S.run permission ~pool combined = Error S.Mismatch);
      assert (!calls = 3);
      assert (S.compose [plan 256 [];plan 1 []] = Error S.Invalid_input);
      let group = unwrap (S.compose (List.init 64 (fun _ -> plan 0 []))) in
      assert (S.compose [group;group] = Error S.Invalid_input);
      let misdeclared = unwrap (S.compose [plan 0 [()];plan 1 []]) in
      assert (S.run permission ~pool misdeclared = Error (S.Database Error.Invalid_data));
      assert (!calls = 3);
      Ok ())));
  print_endline "Factory state order, bounded parent relations, registered plans, guard recheck and atomic short/over-budget refusal verified."
