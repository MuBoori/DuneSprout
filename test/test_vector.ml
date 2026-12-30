open Framework_db

let table = Query.table "fixture_vectors"
let id = Query.Key.identity (Query.column table "id" Sql_type.int64)
let column = Vector.column ~key:id ~name:"embedding" ~dimensions:3
let () =
  assert (Result.is_ok (Vector.input column [|1.;2.;3.|]));
  List.iter (fun values -> assert (Vector.input column values = Error Error.Invalid_data))
    [[||]; [|1.;2.|]; [|1.;2.;3.;4.|]; [|Float.nan;0.;1.|]; [|Float.infinity;0.;1.|]; [|1e100;0.;1.|]];
  assert (Vector.approve ~version:"0.8.6" ~source_sha384:(String.make 96 '0') = Error Error.Invalid_config)


let () =
  let value = Result.get_ok (Vector.input column [|1.;0.;0.|]) in
  List.iter (fun limit ->
    assert (Vector.within_distance Cosine ~max_distance:limit value = Error Error.Invalid_data))
    [-1.;Float.nan;Float.infinity;2.1];
  let narrow = Result.get_ok (Vector.within_distance L2 ~max_distance:1. value) in
  assert (Vector.within_distance Cosine ~max_distance:1. narrow = Error Error.Invalid_data);
  let preserved = Result.get_ok (Vector.within_distance L2 ~max_distance:2. narrow) in
  let plan = Vector.nearest column ~metric:L2 ~mode:Exact ~limit:1 in
  assert (Vector.Adapter.results plan preserved [1L,1.1] = Error Error.Invalid_data)
