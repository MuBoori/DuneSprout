open Framework_db

module Reader = Postgres.Relations

type parent
type child

let parents = Query.table "benchmark_parents"
let children = Query.table "benchmark_children"
let bigint table name = Query.column table name Sql_type.int64
let model table = Relation.public (Query.Key.identity (bigint table "id"))
let parent : parent Relation.model = model parents
let child : child Relation.model = model children
let reference = Relation.required ~name:"benchmark_parent_fk" ~child
    (bigint children "parent_id") ~parent
let related = Relation.has_many reference ~limit:4 (Query.field (bigint children "id"))
let keys = List.init 32 (fun i -> Relation.key parent (Int64.of_int (i + 1)))
let ( let* ) = Result.bind
let checked = function Ok result -> result | Error err -> failwith (Error.message err)

let rec individual access acc = function
  | [] -> Ok (List.rev acc)
  | key :: rest ->
      let* page = Reader.load access related key in
      individual access ((key, page) :: acc) rest

let run binding eager =
  let expected_queries = if eager then 1 else 32 in
  checked (Reader.read ~max_queries:expected_queries binding (fun access ->
    let* rows = if eager then Reader.eager access related keys else individual access [] keys in
    List.iter2 (fun expected (actual, (page : (_, _) Relation.item Relation.page)) ->
      let id = Relation.id expected in
      assert (Relation.id actual = id && not page.has_more);
      List.iter2 (fun offset (item : (_, _) Relation.item) ->
        let wanted = Int64.add (Int64.mul id 10L) offset in
        assert (Relation.id item.key = wanted && item.value = wanted))
        [1L; 2L; 3L; 4L] page.items) keys rows;
    let* used = Reader.queries_used access in
    assert (used = expected_queries);
    Ok ()))

let filter_parents constructor =
  let scalar = Sql_type.scalar Sql_type.int64 in
  constructor reference ~params:(Sql_type.pair scalar scalar) (Query.field (bigint parents "id"))
    ~where:(Query.compare_value (bigint parents "id") Le (Query.left (Query.param Sql_type.int64)))
    ~child_where:(Query.compare_value (bigint children "id") Ge (Query.right scalar (Query.param Sql_type.int64)))
    ~limit:32

let check_filter binding selector first =
  checked (Reader.read ~max_queries:1 binding (fun access ->
    let* rows = Reader.select_parents access selector (64L,331L) in
    assert (List.length rows = 32);
    List.iteri (fun offset (row : (_, _) Relation.item) ->
      let expected = Int64.of_int (first + offset) in
      assert (Relation.id row.key = expected && row.value = expected)) rows;
    let* used = Reader.queries_used access in
    assert (used = 1);
    Ok ()))

let () = Eio_main.run @@ fun env ->
  let config = checked (Postgres.Config.runtime ~uri:(Sys.getenv "FRAMEWORK_TEST_APP_URI") ()) in
  let clock = Eio.Stdenv.mono_clock env in
  checked (Postgres.with_pool ~stdenv:(env :> Caqti_eio.stdenv) config (fun pool ->
    let* binding = Reader.bind ~pool [Relation.Model parent; Relation.Model child] in
    let present = filter_parents Relation.where_has and absent = filter_parents Relation.where_doesnt_have in
    let measure name trial operation =
      let start = Eio.Time.Mono.now clock in
      operation ();
      let elapsed = Mtime.span start (Eio.Time.Mono.now clock) in
      Printf.printf "%s %d %.6f\n%!" name trial (Mtime.Span.to_float_ns elapsed /. 1e6) in
    let compare_pair left right =
      let run_pair trial (name,operation) = measure name trial operation in
      snd left ();
      snd right ();
      for trial = 1 to 20 do
        List.iter (run_pair trial) (if trial mod 2 = 0 then [right;left] else [left;right])
      done in
    compare_pair ("eager",fun () -> run binding true) ("individual",fun () -> run binding false);
    compare_pair ("where_has",fun () -> check_filter binding present 33)
      ("where_doesnt_have",fun () -> check_filter binding absent 1);
    Ok ()))
