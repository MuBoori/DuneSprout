open Framework_db
module Q = Query
module S = Sql_type
module R = Q.Read

let table = Q.table "union_a"
let other = Q.table "union_b"
let label relation max_bytes = Q.column relation "label" (S.text ~max_bytes ())
let row = Q.field_as (label table 32) ~alias:"result_label"
let branch relation projected = R.branch relation projected ~where:Q.all ~order_by:[] ~limit:4
let first = branch table row
let second = branch other (Q.field_as (label other 32) ~alias:"ignored_label")
let rejects f =
  match f () with
  | _ -> failwith "invalid read declaration accepted"
  | exception Invalid_argument _ -> ()
let () =
  let q = R.union ~params:S.unit ~order_by:[R.Asc 1] ~limit:3 [first;second] in
  assert (List.sort Stdlib.compare (Q.Adapter.sources (Q.Adapter.read_statement q)) =
    List.sort Stdlib.compare [table;other]);
  rejects (fun () -> Q.Adapter.target (Q.Adapter.read_statement q));
  let same = R.union_all ~params:S.unit ~order_by:[] ~limit:3 [first;first] in
  assert (Q.Adapter.target (Q.Adapter.read_statement same) = table);
  let ordinary = R.select table ~params:S.unit row ~where:Q.all ~order_by:[] ~limit:3 in
  assert (Q.Adapter.target (Q.Adapter.read_statement ordinary) = table);
  rejects (fun () -> R.union ~params:S.unit ~order_by:[] ~limit:3 [first]);
  rejects (fun () -> R.union ~params:S.unit ~order_by:[R.Desc 2] ~limit:3 [first;second]);
  rejects (fun () -> R.union ~params:S.unit ~order_by:[] ~limit:3
    [first;branch other (Q.field (label other 64))]);
  rejects (fun () -> R.union ~params:S.unit ~order_by:[] ~limit:3
    (List.init 9 (fun _ -> first)));
  rejects (fun () -> R.union ~params:(S.scalar S.int64) ~order_by:[] ~limit:3
    [branch table row;branch table row]);
  let full = R.branch table row ~where:Q.all ~order_by:[] ~limit:1000 in
  rejects (fun () -> R.union ~params:S.unit ~order_by:[] ~limit:3 [first;full]);
  rejects (fun () -> branch other row)

let () =
  let query inner where inner_where =
    R.select_related ~presence:Absent ~outer:(label table 32) ~inner ~params:S.unit row
      ~where ~inner_where ~order_by:[] ~limit:3 in
  let applied = query (label other 32) Q.all Q.all |> Q.Adapter.read_statement in
  assert (List.length (Q.Adapter.sources applied) = 2);
  rejects (fun () -> Q.Adapter.target applied);
  rejects (fun () -> query (label other 64) Q.all Q.all);
  let local table = Q.is_null (Q.column table "label" (S.option (S.text ~max_bytes:32 ()))) in
  rejects (fun () -> query (label other 32) (local other) Q.all);
  rejects (fun () -> query (label other 32) Q.all (local table));
  let rec doubled n = if n=0 then Q.all else let p = doubled (n-1) in Q.and_ p p in
  rejects (fun () -> query (label other 32) (doubled 5) (doubled 5))

let () =
  let module E = Q.Expression in
  let field = E.column (label table 32) in
  let named value = E.field ~alias:"name" value in
  let query fields = R.select_expressions table ~params:S.unit fields ~where:Q.all ~order_by:[] ~limit:4 in
  rejects (fun () -> E.field ~alias:"bad.name" field);
  rejects (fun () -> query (named (E.column (label other 32))));
  rejects (fun () -> E.pair (named field) (named (E.column (label other 32))));
  let optional = E.column (Q.column table "optional" (S.option (S.text ~max_bytes:32 ()))) in
  rejects (fun () -> E.coalesce optional ~fallback:(E.column (label table 64)));
  rejects (fun () -> E.coalesce optional ~fallback:(E.column (label other 32)));
  let longest = List.fold_left (fun e () -> E.lower e) field (List.init 31 (fun _ -> ())) in
  ignore (query (named longest));
  rejects (fun () -> E.lower longest);
  let two = E.pair (named field) (named field) in
  let four = E.pair two two in
  let eight = E.pair four four in
  let sixteen = E.pair eight eight in
  let thirty_two = E.pair sixteen sixteen in
  ignore (query thirty_two);
  rejects (fun () -> E.pair thirty_two (named field));
  rejects (fun () -> query (named (E.column (label table 65536))))

let () =
  let left_on = label table 32 and right_on = label other 32 in
  let result = Q.field right_on in
  let join ~right_on ~right_row ~right_where ~order_by ~limit =
    R.left_join ~params:S.unit ~left_on ~right_on row right_row
      ~left_where:Q.all ~right_where ~order_by ~limit in
  let build () = join ~right_on ~right_row:result ~right_where:Q.all ~order_by:[] ~limit:10 in
  let applied = Q.Adapter.read_statement (build ()) in
  assert (List.length (Q.Adapter.sources applied) = 2);
  rejects (fun () -> Q.Adapter.target applied);
  rejects (fun () -> join ~right_on:(label other 64) ~right_row:result ~right_where:Q.all ~order_by:[] ~limit:10);
  rejects (fun () -> join ~right_on ~right_row:row ~right_where:Q.all ~order_by:[] ~limit:10);
  rejects (fun () -> join ~right_on ~right_row:result
    ~right_where:(Q.is_null (Q.column table "nullable" (S.option S.int64))) ~order_by:[] ~limit:10);
  rejects (fun () -> join ~right_on ~right_row:result ~right_where:Q.all ~order_by:[R.Right (Q.asc left_on)] ~limit:10);
  rejects (fun () -> join ~right_on ~right_row:result ~right_where:Q.all ~order_by:[] ~limit:1001);
  let wide = Q.field (label other 65536) in
  rejects (fun () -> join ~right_on ~right_row:wide ~right_where:Q.all ~order_by:[] ~limit:100);
  let sixteen row =
    let two = Q.pair row row in
    let four = Q.pair two two in
    let eight = Q.pair four four in
    Q.pair eight eight in
  let left = sixteen row and right = sixteen result in
  ignore (R.inner_join ~params:S.unit ~left_on ~right_on left right
    ~left_where:Q.all ~right_where:Q.all ~order_by:[] ~limit:1);
  rejects (fun () -> R.left_join ~params:S.unit ~left_on ~right_on left right
    ~left_where:Q.all ~right_where:Q.all ~order_by:[] ~limit:1)

let () =
  let id t = Q.column t "id" S.int64 in
  let left = Q.field (id table) and right = Q.field (label other 4086) in
  let joined limit = R.left_join ~params:S.unit ~left_on:(id table) ~right_on:(id other)
    left right ~left_where:Q.all ~right_where:Q.all ~order_by:[] ~limit in
  ignore (joined 63);
  rejects (fun () -> joined 64)
