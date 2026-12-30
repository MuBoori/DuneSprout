open Framework_db
module Q = Query
module R = Q.Read
module P = Postgres
module S = Sql_type
let checked = function Ok v -> v | Error e -> failwith (Error.message e)

let table_a = Q.table "union_a"
let table_b = Q.table "union_b"
let id table = Q.column table "id" S.int64
let label_type = S.option (S.text ~max_bytes:32 ())
let label table = Q.column table "label" label_type
let payload table = Q.column table "payload" (S.jsonb ())
let id_param = S.scalar S.int64
let params = S.pair id_param id_param

let branch table row ~where ~order_by ~limit = R.branch table row ~where ~order_by ~limit
let left = branch table_a (Q.field_as (label table_a) ~alias:"result_label")
  ~where:(Q.compare_value (id table_a) Q.Le (Q.right id_param (Q.param S.int64)))
  ~order_by:[Q.asc (id table_a)] ~limit:3
let right = branch table_b (Q.field_as (label table_b) ~alias:"right_label")
  ~where:(Q.compare_value (id table_b) Q.Ge (Q.left (Q.param S.int64)))
  ~order_by:[Q.asc (id table_b)] ~limit:3

let distinct = R.union ~params ~order_by:[R.Asc 1] ~limit:10 [left;right]
let repeated = R.union_all ~params ~order_by:[R.Asc 1] ~limit:10 [left;right]
let clipped = R.union_all ~params ~order_by:[R.Desc 1] ~limit:2 [left;right]
let json =
  let input table = branch table (Q.field (payload table))
    ~where:Q.all ~order_by:[Q.asc (id table)] ~limit:3 in
  R.union ~params:S.unit ~order_by:[R.Asc 1] ~limit:6 [input table_a;input table_b]
let left_join ~limit =
  R.left_join ~params ~left_on:(label table_a) ~right_on:(label table_b)
    (Q.field (id table_a)) (Q.field (label table_b))
    ~left_where:(Q.compare_value (id table_a) Q.Le (Q.right id_param (Q.param S.int64)))
    ~right_where:(Q.compare_value (id table_b) Q.Ge (Q.left (Q.param S.int64)))
    ~order_by:[R.Left (Q.asc (id table_a)); R.Right (Q.asc (id table_b))] ~limit

let nullable_match =
  let match_id table = Q.column table "match_id" S.int64 in
  R.left_join ~params:S.unit ~left_on:(match_id table_a) ~right_on:(match_id table_b)
    (Q.field (id table_a)) (Q.field (label table_b)) ~left_where:Q.all ~right_where:Q.all
    ~order_by:[R.Left (Q.asc (id table_a)); R.Right (Q.asc (id table_b))] ~limit:10

let inner_join =
  R.inner_join ~params:S.unit ~left_on:(label table_a) ~right_on:(label table_b)
    (Q.field (id table_a)) (Q.field (id table_b)) ~left_where:Q.all ~right_where:Q.all
    ~order_by:[R.Left (Q.asc (id table_a)); R.Right (Q.desc (id table_b))] ~limit:3

let includes needle text =
  let rec at pos =
    pos + String.length needle <= String.length text &&
    (String.sub text pos (String.length needle) = needle || at (pos+1)) in at 0
let () = Eio_main.run @@ fun env ->
  let config = checked (P.Config.runtime ~uri:(Sys.getenv "FRAMEWORK_TEST_APP_URI") ()) in
  checked (P.with_pool ~stdenv:(env :> Caqti_eio.stdenv) config (fun pool ->
    let module E = Q.Expression in
    let backup = Q.column table_a "backup" (S.text ~max_bytes:32 ()) in
    let too_wide = R.select_expressions table_a ~params:id_param
      (E.field ~alias:"label" (E.lower (E.column backup)))
      ~where:(Q.equal (id table_a) (Q.param S.int64)) ~order_by:[] ~limit:1 in
    assert (P.use pool (fun session -> P.collect session (Q.Adapter.read_statement too_wide) 4L)
      = Error Error.Invalid_data);
    let router = P.Read_router.create ~primary:pool ~standby:pool in
    assert (checked (P.Read_router.collect router (left_join ~limit:4) (104L,3L)) =
      [1L,Some (Some "a"); 2L,None; 3L,Some (Some "a")]);
    assert (P.Read_router.collect ~consistency:May_lag router inner_join () = Error Error.Invalid_config);
    assert (checked (P.Read_router.collect router inner_join ()) = [1L,105L;1L,103L;3L,105L]);
    assert (checked (P.Read_router.collect router nullable_match ()) =
      [1L,Some (Some "b"); 2L,Some None; 3L,Some (Some "a"); 4L,None]);
    let oversized_right =
      R.left_join ~params:id_param ~left_on:(id table_a) ~right_on:(id table_a)
        (Q.field (id table_a)) (Q.field backup) ~left_where:(Q.equal (id table_a) (Q.param S.int64))
        ~right_where:Q.all ~order_by:[] ~limit:1 in
    assert (P.Read_router.collect router oversized_right 4L = Error Error.Invalid_data);
    let outer_flag = Q.column table_b "outer_flag" S.bool in
    let missing_right_filter =
      R.left_join ~params:(S.scalar S.bool) ~left_on:(label table_a) ~right_on:(label table_b)
        (Q.field (id table_a)) (Q.field (label table_b)) ~left_where:Q.all
        ~right_where:(Q.equal outer_flag (Q.param S.bool)) ~order_by:[] ~limit:4 in
    assert (P.Read_router.collect router missing_right_filter true = Error Error.Database);
    let filter_text =
      R.left_join ~params:(S.scalar label_type) ~left_on:(id table_a) ~right_on:(id table_a)
        (Q.field (id table_a)) (Q.field (label table_a)) ~left_where:Q.all
        ~right_where:(Q.equal (label table_a) (Q.param label_type))
        ~order_by:[R.Left (Q.asc (id table_a))] ~limit:2 in
    assert (checked (P.Read_router.collect router filter_text (Some "' OR TRUE --")) =
      [1L,None;2L,None]);
    print_endline "Verified bounded inner and left joins, separate filters, NULL decoding, and the read router.";
    P.use pool (fun session ->
      let collect q p = checked (P.collect session (Q.Adapter.read_statement q) p) in
      let args = 101L,3L in
      assert (collect distinct args = [Some "a"; Some "b"; None]);
      assert (collect repeated args = [Some "a"; Some "a"; Some "a"; Some "b"; None; None]);
      assert (collect clipped args = [None; None]);
      assert (collect distinct (103L,1L) = [Some "a"; Some "z"]);
      let related presence = R.select_related ~presence ~outer:(label table_a) ~inner:(label table_b)
        ~params (Q.field (id table_a))
        ~where:(Q.compare_value (id table_a) Q.Le (Q.right id_param (Q.param S.int64)))
        ~inner_where:(Q.compare_value (id table_b) Q.Ge (Q.left (Q.param S.int64)))
        ~order_by:[Q.asc (id table_a)] ~limit:4 in
      assert (collect (related Exists) (103L,4L) = [1L;3L]);
      assert (collect (related Absent) (103L,4L) = [2L;4L]);
      assert (collect (related Exists) (106L,4L) = []);
      let self = R.select_related ~presence:Exists ~outer:(label table_a) ~inner:(label table_a)
        ~params:id_param (Q.field (id table_a)) ~where:Q.all
        ~inner_where:(Q.equal (id table_a) (Q.param S.int64))
        ~order_by:[Q.asc (id table_a)] ~limit:4 in
      assert (collect self 3L = [1L;3L]);
      let display = E.coalesce (E.column (label table_a)) ~fallback:(E.column backup) in
      let fields = E.pair (E.field ~alias:"display" (E.lower display))
        (E.field ~alias:"characters" (E.char_length display)) in
      let computed = R.select_expressions table_a ~params:id_param fields
        ~where:(Q.compare_value (id table_a) Q.Le (Q.param S.int64))
        ~order_by:[Q.asc (id table_a)] ~limit:4 in
      assert (collect computed 3L = ["a",1;"été",3;"a",1]);
      print_endline "Verified typed COALESCE, lowercase, Unicode character count and computed byte limits.";
      let rendered = Q.sql (Q.Adapter.read_statement distinct) in
      assert (includes "AS \"result_label\"" rendered && not (includes "right_label" rendered));
      assert (includes "<= $2" rendered && includes ">= $1" rendered);
      let values = List.map Jsonb.to_string (collect json ()) in
      assert (values = ["1.5";"2";"10"] || values = ["1.500";"2";"10"]);
      let wrong_column = Q.column table_b "outer_flag" S.bool in
      let missing = R.select_related ~presence:Exists ~outer:(label table_a) ~inner:(label table_b)
        ~params:(S.scalar S.bool) (Q.field (id table_a)) ~where:Q.all
        ~inner_where:(Q.equal wrong_column (Q.param S.bool)) ~order_by:[] ~limit:4 in
      assert (P.collect session (Q.Adapter.read_statement missing) true = Error Error.Database);
      print_endline "Verified correlated presence and absence, self-correlation, independent filters and SQL NULL semantics.";
      print_endline "Verified cross-table UNION and UNION ALL, aliases, both parameter positions, NULL and JSONB comparison semantics.";
      Ok ())))
