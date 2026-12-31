open Framework_db

let rejects f = match f () with
  | _ -> Alcotest.fail "unsafe declaration accepted"
  | exception Invalid_argument _ -> ()

let text_contract () =
  let scalar = Sql_type.text ~max_bytes:4 () in
  let codec = Sql_type.scalar scalar in
  let module A = Sql_type.Adapter in
  let wire value = "\000" ^ String.make 1 (Char.chr (String.length value)) ^ value in
  List.iter (fun value ->
    assert (A.accepts scalar value);
    assert (A.cursor_encode ~limit:6 codec value = Ok (wire value));
    assert (A.cursor_decode ~limit:6 codec (wire value) = Ok value))
    [""; "ab"; "é"; "🙂"];
  List.iter (fun value ->
    assert (not (A.accepts scalar value));
    assert (A.cursor_encode ~limit:6 codec value = Error Error.Invalid_data);
    assert (A.cursor_decode ~limit:6 codec (wire value) = Error Error.Invalid_data))
    ["\x80"; "\xc0\xaf"; "\xe2\x82"; "\xed\xa0\x80"; "a\000"; "🙂!"]

let integer_contract () =
  let module A = Sql_type.Adapter in
  let codec = Sql_type.scalar Sql_type.int32 in
  let wire value =
    let buffer = Buffer.create 8 in
    Buffer.add_int64_be buffer value;
    Buffer.contents buffer in
  List.iter (fun value ->
    let encoded = wire (Int64.of_int32 value) in
    assert (A.cursor_encode ~limit:8 codec value = Ok encoded);
    assert (A.cursor_decode ~limit:8 codec encoded = Ok value))
    [Int32.min_int; 0l; Int32.max_int];
  List.iter (fun value ->
    assert (A.cursor_decode ~limit:8 codec (wire value) = Error Error.Invalid_data))
    [Int64.pred (Int64.of_int32 Int32.min_int); Int64.succ (Int64.of_int32 Int32.max_int)];
  assert (A.cursor_encode ~limit:7 codec 0l = Error Error.Invalid_data);
  assert (A.cursor_decode ~limit:7 codec (wire 0L) = Error Error.Invalid_data);
  assert (A.cursor_shape codec = Ok "I");
  assert (A.cursor_shape (Sql_type.scalar Sql_type.int) = Ok "i");
  assert (A.cursor_shape (Sql_type.scalar Sql_type.int64) = Ok "b");
  assert (A.descriptor Sql_type.int32 <> A.descriptor Sql_type.int);
  assert (A.descriptor Sql_type.int32 <> A.descriptor Sql_type.int64)

let jsonb_cursor_binding () =
  let table = Query.table "records" in
  let id = Query.column table "id" Sql_type.int64 in
  let rank = Query.column table "rank" Sql_type.int in
  let visible = Query.column table "visible" Sql_type.bool in
  let details = Query.column table "details" (Sql_type.option (Sql_type.jsonb ())) in
  let flag = Sql_type.scalar Sql_type.bool in
  let params = Sql_type.pair flag (Sql_type.scalar Sql_type.json_key) in
  let where = Query.and_ (Query.equal visible (Query.left (Query.param Sql_type.bool)))
    (Query.Jsonb.has_key (Query.Jsonb.optional details) (Query.right flag (Query.param Sql_type.json_key))) in
  let row = Query.field id in
  let select = Query.select table ~params row ~where ~order_by:[] ~limit:2 in
  assert (String.ends_with ~suffix:{|WHERE ("visible" = $1 AND "details" OPERATOR(pg_catalog.?) CAST($2 AS pg_catalog.text)) LIMIT 2|} (Query.sql select));
  let layout = Query.Keyset.select ~params row ~where ~sort:rank ~tie:(Query.Key.identity id)
    ~direction:Ascending ~size:2 in
  let key = Result.get_ok (Jsonb.key_of_string "known") in
  let signed_filter = {|("visible" = $1 AND pg_catalog.jsonb_exists("details", CAST($2 AS pg_catalog.text)))|} in
  let asc = {| ORDER BY "public"."records"."rank" ASC, "public"."records"."id" ASC LIMIT 3|} in
  let desc = {| ORDER BY "public"."records"."rank" DESC, "public"."records"."id" DESC LIMIT 3|} in
  (match Result.get_ok (Query.Adapter.cursor_context layout (true,key)) with
   | first :: following :: _ ->
       assert (String.ends_with ~suffix:("WHERE " ^ signed_filter ^ asc) first);
       assert (String.ends_with ~suffix:("WHERE (" ^ signed_filter ^ {| AND ("rank", "id") > ($3, $4))|} ^ asc) following)
   | _ -> Alcotest.fail "missing authenticated statement context");
  let preceding = Query.Adapter.cursor_backward_statement layout in
  assert (String.ends_with ~suffix:("WHERE (" ^ signed_filter ^ {| AND ("rank", "id") < ($3, $4))|} ^ desc) preceding)

let locked_budget () =
  let table = Query.table "locks" in
  let id = Query.column table "id" Sql_type.int64 in
  let key = Query.Key.identity id in
  let lock row = Query.lock_key key row in
  let external_id = Query.column (Query.table "other") "id" Sql_type.int64 in
  rejects (fun () -> lock (Query.pair (Query.field id) (Query.field external_id)));
  let wide = Query.field (Query.column table "wide" (Sql_type.text ~max_bytes:65536 ())) in
  ignore (lock wide);
  rejects (fun () -> lock (Query.pair wide wide));
  let double r = Query.pair r r in
  let fields32 = Query.field id |> double |> double |> double |> double |> double in
  ignore (lock fields32);
  rejects (fun () -> lock (Query.pair fields32 (Query.field id)))

let identifiers () =
  List.iter (fun value -> rejects (fun () -> Identifier.make value))
    [""; "1notes"; "Notes"; "notes;DROP TABLE users"; "public.notes"; "a\000b"; String.make 64 'a'];
  Alcotest.(check string) "quoted name" "\"notes_2\"" (Identifier.quoted (Identifier.make "notes_2"))

let named_parameters () =
  let table = Query.table "notes" in
  let n = Sql_type.int64 and text = Sql_type.text ~max_bytes:160 () in
  let owner = Query.column table "owner_id" n and id = Query.column table "id" n
  and revision = Query.column table "revision" n and body = Query.column table "body" text in
  let replace = Query.Params.(build (n @: n @: n @: n @: last text)) @@
    fun params recipient note_id expected next contents ->
      Query.update table ~params [Query.set revision next; Query.set body contents]
        ~where:(Query.and_ (Query.equal owner recipient)
          (Query.and_ (Query.equal id note_id) (Query.equal revision expected))) in
  Alcotest.(check string) "bindings follow declaration order across SET and WHERE"
    {|UPDATE "public"."notes" SET "revision" = $4, "body" = $5 WHERE ("owner_id" = $1 AND ("id" = $2 AND "revision" = $3))|}
    (Query.sql replace);
  let count = Query.Params.(build (last n)) @@ fun params recipient ->
    Query.count table ~params ~where:(Query.equal owner recipient) in
  assert (String.ends_with ~suffix:{|WHERE "owner_id" = $1|} (Query.sql count));
  rejects (fun () -> Query.Params.(build (n @: last (Sql_type.text ~max_bytes:159 ()))) @@
    fun params note_id contents ->
      Query.update table ~params [Query.set body contents] ~where:(Query.equal id note_id))

let queries () =
  let table = Query.table "notes" in
  let text = Sql_type.text ~max_bytes:64 () in
  let id = Query.column table "id" Sql_type.int64 and body = Query.column table "body" text in
  let params = Sql_type.pair (Sql_type.scalar text) (Sql_type.scalar Sql_type.int64) in
  let update = Query.update table ~params [Query.set body (Query.left (Query.param text))]
      ~where:(Query.equal id (Query.right (Sql_type.scalar text) (Query.param Sql_type.int64))) in
  Alcotest.(check string) "separate positional parameters"
    "UPDATE \"public\".\"notes\" SET \"body\" = $1 WHERE \"id\" = $2" (Query.sql update);
  let find = Query.find table ~params:(Sql_type.scalar Sql_type.int64)
      (Query.pair (Query.field id) (Query.field body)) ~where:(Query.equal id (Query.param Sql_type.int64)) in
  let id_projection =
    "CAST(CASE WHEN pg_catalog.octet_length(CAST(\"id\" AS TEXT)) > 24 THEN 'scalar is too long' ELSE CAST(\"id\" AS TEXT) END AS BIGINT)" in
  Alcotest.(check string) "bounded row and text projection"
    ("SELECT " ^ id_projection
     ^ ", left(\"body\", 65) FROM \"public\".\"notes\" WHERE \"id\" = $1 LIMIT 2")
    (Query.sql find);
  let nullable = Sql_type.option text in
  let nickname = Query.column table "nickname" nullable in
  let by_nickname = Query.find table ~params:(Sql_type.scalar nullable) (Query.field id)
      ~where:(Query.equal nickname (Query.param nullable)) in
  Alcotest.(check string) "nullable equality includes matching nulls"
    ("SELECT " ^ id_projection
     ^ " FROM \"public\".\"notes\" WHERE \"nickname\" IS NOT DISTINCT FROM $1 LIMIT 2") (Query.sql by_nickname);
  let active = Query.column table "active" Sql_type.bool in
  let nested = Sql_type.pair (Sql_type.scalar text)
      (Sql_type.pair (Sql_type.scalar Sql_type.int64) (Sql_type.scalar Sql_type.bool)) in
  let where = Query.and_ (Query.equal body (Query.left (Query.param text)))
      (Query.and_ (Query.equal id (Query.right (Sql_type.scalar text) (Query.left (Query.param Sql_type.int64))))
         (Query.equal active (Query.right (Sql_type.scalar text) (Query.right (Sql_type.scalar Sql_type.int64) (Query.param Sql_type.bool))))) in
  Alcotest.(check string) "nested parameter indices"
    ("SELECT " ^ id_projection
     ^ " FROM \"public\".\"notes\" WHERE (\"body\" = $1 AND (\"id\" = $2 AND \"active\" = $3)) LIMIT 2")
    (Query.sql (Query.find table ~params:nested (Query.field id) ~where))

let rejects_mismatched_column_params () =
  let table = Query.table "notes" in
  let short = Sql_type.text ~max_bytes:4 () and long = Sql_type.text ~max_bytes:8 () in
  let body = Query.column table "body" short in
  rejects (fun () -> Query.between_columns body ~lower:body ~upper:(Query.column table "wide" long));
  rejects (fun () -> Query.between_columns body ~lower:(Query.column (Query.table "other") "body" short) ~upper:body);
  rejects (fun () -> Query.compare_columns body `Eq (Query.column table "wide" long));
  rejects (fun () -> Query.compare_columns body `Lt (Query.column (Query.table "other") "body" short));
  rejects (fun () -> Query.not_equal body (Query.param long));
  rejects (fun () -> Query.equal body (Query.param long));
  rejects (fun () -> Query.set body (Query.param long));
  let nullable_body = Query.column table "nullable_body" (Sql_type.option short) in
  rejects (fun () -> Query.not_equal nullable_body (Query.param (Sql_type.option long)));
  rejects (fun () -> Query.equal nullable_body (Query.param (Sql_type.option long)))

let rejects_mismatched_declared_params () =
  let table = Query.table "notes" in
  let short = Sql_type.text ~max_bytes:4 () and long = Sql_type.text ~max_bytes:8 () in
  let body = Query.column table "body" short in
  let where = Query.equal body (Query.param short) in
  let assignment = Query.set body (Query.param short) in
  rejects (fun () -> Query.find table ~params:(Sql_type.scalar long) (Query.field body) ~where);
  rejects (fun () -> Query.insert table ~params:(Sql_type.scalar long) [assignment] ~returning:(Query.field body));
  let other_body = Query.column table "other_body" long in
  let params = Sql_type.pair (Sql_type.scalar long) (Sql_type.scalar short) in
  let where = Query.and_ (Query.equal body (Query.left (Query.param short)))
      (Query.equal other_body (Query.right (Sql_type.scalar short) (Query.param long))) in
  rejects (fun () -> Query.delete table ~params ~where);
  let where = Query.and_ (Query.equal body (Query.param short))
      (Query.equal other_body (Query.param long)) in
  rejects (fun () -> Query.delete table ~params:(Sql_type.scalar short) ~where)

let rejects_nested_options () =
  rejects (fun () -> Sql_type.option (Sql_type.option Sql_type.int))

let classifies_mutations () =
  let table = Query.table "notes" in
  let body_type = Sql_type.text ~max_bytes:64 () in
  let body = Query.column table "body" body_type in
  let row = Query.field body in
  let params = Sql_type.scalar body_type in
  let assignment = Query.set body (Query.param body_type) in
  let check expected name query =
    Alcotest.(check bool) name expected (Query.Adapter.is_mutation query)
  in
  check false "select" (Query.select table ~params:Sql_type.unit row ~where:Query.all ~order_by:[] ~limit:1);
  check false "find" (Query.find table ~params:Sql_type.unit row ~where:Query.all);
  check true "insert" (Query.insert table ~params [assignment] ~returning:row);
  check true "update" (Query.update table ~params [assignment] ~where:Query.all);
  check true "delete" (Query.delete table ~params:Sql_type.unit ~where:Query.all)

let invalid_queries () =
  let table = Query.table "notes" and other = Query.table "accounts" in
  let body = Query.column table "body" (Sql_type.text ()) in
  let external_id = Query.column other "id" Sql_type.int64 in
  let select limit = Query.select table ~params:Sql_type.unit (Query.field body) ~where:Query.all ~order_by:[] ~limit in
  rejects (fun () -> select 0);
  rejects (fun () -> select 1001);
  rejects (fun () -> select 1000); (* Text wire budget exceeds 1 MiB. *)
  rejects (fun () -> Query.select table ~params:Sql_type.unit (Query.field external_id) ~where:Query.all ~order_by:[] ~limit:1);
  rejects (fun () -> Query.find table ~params:(Sql_type.scalar Sql_type.int64) (Query.field body) ~where:Query.all);
  let set = Query.set body (Query.param (Sql_type.text ())) in
  rejects (fun () -> Query.insert table ~params:(Sql_type.scalar (Sql_type.text ())) [set; set] ~returning:(Query.field body));
  rejects (fun () -> Query.update table ~params:Sql_type.unit [] ~where:Query.all)

let predicate_limits () =
  let table = Query.table "notes" in
  let id = Query.column table "id" Sql_type.int64 in
  let equal = Query.equal id (Query.param Sql_type.int64) in
  let rec double n predicate =
    if n = 0 then predicate else double (n - 1) (Query.and_ predicate predicate) in
  let repeated = double 6 equal in
  ignore (Query.find table ~params:(Sql_type.scalar Sql_type.int64) (Query.field id) ~where:repeated);
  rejects (fun () -> Query.and_ repeated equal);
  rejects (fun () -> Query.not_ repeated);
  let rec negate n predicate =
    if n = 0 then predicate else negate (n - 1) (Query.not_ predicate) in
  ignore (Query.count table ~params:(Sql_type.scalar Sql_type.int64) ~where:(negate 63 equal));
  rejects (fun () -> negate 64 equal);
  let bound = Query.param Sql_type.int64 in
  let range = Query.between id ~lower:bound ~upper:bound in
  let at_limit = double 5 range in
  ignore (Query.count table ~params:(Sql_type.scalar Sql_type.int64) ~where:at_limit);
  rejects (fun () -> Query.or_ at_limit equal);
  let text = Query.column table "name" (Sql_type.text ~max_bytes:16 ()) in
  rejects (fun () -> Query.compare_value text Lt (Query.param (Sql_type.text ~max_bytes:17 ())));
  let absent = Query.is_null (Query.column table "nick" (Sql_type.option Sql_type.int64)) in
  rejects (fun () -> Query.or_ repeated absent);
  let other = Query.table "other" in
  let mixed = Query.or_ equal (Query.is_not_null (Query.column other "num" (Sql_type.option Sql_type.int64))) in
  rejects (fun () -> Query.count table ~params:(Sql_type.scalar Sql_type.int64) ~where:mixed);
  let true_leaves = double 6 Query.all in
  ignore (Query.find table ~params:Sql_type.unit (Query.field id) ~where:true_leaves);
  rejects (fun () -> Query.and_ true_leaves Query.all)

let ordering_limits () =
  let table = Query.table "notes" in
  let id = Query.column table "id" Sql_type.int64 in
  let order = Query.asc id in
  let select order_by =
    Query.select table ~params:Sql_type.unit (Query.field id) ~where:Query.all ~order_by ~limit:1 in
  let maximum = List.init 32 (fun _ -> order) in
  ignore (select maximum);
  rejects (fun () -> select (order :: maximum));
  let rec cyclic = order :: cyclic in
  rejects (fun () -> select cyclic)

let schema () =
  let table = Query.table "notes" in
  let ddl = Schema.create_table table [Schema.id "id"; Schema.column "body" (Sql_type.text ~max_bytes:100 ())] in
  Alcotest.(check string) "identity and byte constraint"
    "CREATE TABLE \"public\".\"notes\" (\"id\" BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY, \"body\" TEXT NOT NULL CHECK (octet_length(\"body\") <= 100))" (Schema.sql ddl);
  rejects (fun () -> Schema.create_table table []);
  rejects (fun () -> Schema.create_table table [Schema.id "id"; Schema.column "id" Sql_type.int]);
  rejects (fun () -> Schema.create_index ~name:"empty_index" table []);
  rejects (fun () -> Schema.create_index ~name:"index;bad" table ["body"]);
  rejects (fun () -> Sql_type.text ~max_bytes:0 ())

let time_bounds () =
  let get = function Ok value -> value | Error e -> Alcotest.fail (Error.message e) in
  let invalid = function Error Error.Invalid_data -> () | _ -> Alcotest.fail "expected Invalid_data" in
  let maximum = 253402300799999L and month = 2678400000L in
  let instant n = get (Db_time.of_epoch_ms n) in
  let span n = get (Db_time.span_ms n) in
  List.iter (fun n -> invalid (Db_time.of_epoch_ms n)) [Int64.min_int; -1L; Int64.succ maximum; Int64.max_int];
  List.iter (fun n -> invalid (Db_time.span_ms n)) [-1L; 0L; Int64.succ month; Int64.max_int];
  List.iter (fun n -> Alcotest.(check int64) "round trip" n (Db_time.to_epoch_ms (instant n))) [0L; maximum];
  let start = instant (Int64.sub maximum month) in
  let finish = get (Db_time.add start (span month)) in
  Alcotest.(check int) "31 days reaches last instant" 0 (Db_time.compare finish (instant maximum));
  Alcotest.(check bool) "ordered" true (Db_time.compare start finish < 0);
  invalid (Db_time.add (instant (Int64.succ (Int64.sub maximum month))) (span month));
  invalid (Db_time.add finish (span 1L))

let time_predicate () =
  let table = Query.table "events" in
  let time = Query.column table "instant" Db_time.scalar in
  let leaf = Query.at_or_before time (Query.param Db_time.scalar) in
  let rec double n p = if n = 0 then p else double (n - 1) (Query.and_ p p) in
  let query where = Query.find table ~params:(Sql_type.scalar Db_time.scalar) (Query.field time) ~where in
  let projection = "CAST(CASE WHEN pg_catalog.octet_length(CAST(\"instant\" AS TEXT)) > 24 THEN 'scalar is too long' ELSE CAST(\"instant\" AS TEXT) END AS BIGINT)" in
  Alcotest.(check string) "bounded projection and indexed predicate"
    ("SELECT " ^ projection ^ " FROM \"public\".\"events\" WHERE \"instant\" <= $1 LIMIT 2")
    (Query.sql (query leaf));
  ignore (query (double 6 leaf));
  rejects (fun () -> Query.and_ (double 6 leaf) leaf)

let exact_conflict () =
  let table = Query.table "buckets" and other = Query.table "others" in
  let short = Sql_type.text ~max_bytes:5 () and long = Sql_type.text ~max_bytes:6 () in
  let key = Query.column table "key" short in
  let conflict = Query.Key.unique key in
  let declare table conflict col scalar =
    Query.insert_if_absent table ~conflict ~params:(Sql_type.scalar scalar)
      [Query.set col (Query.param scalar)] ~returning:(Query.field col) in
  let insert = declare table conflict key short in
  Alcotest.(check bool) "classified as mutation" true (Query.Adapter.is_mutation insert);
  Alcotest.(check string) "exact conflict target"
    "INSERT INTO \"public\".\"buckets\" (\"key\") VALUES ($1) ON CONFLICT (\"key\") DO NOTHING RETURNING left(\"key\", 6)"
    (Query.sql insert);
  rejects (fun () -> Query.Key.unique (Query.column table "key" (Sql_type.option short)));
  rejects (fun () -> declare table conflict (Query.column table "key" long) long);
  rejects (fun () -> declare table conflict (Query.column table "other_key" short) short);
  let foreign = Query.column other "key" short in
  rejects (fun () -> declare table conflict foreign short);
  rejects (fun () -> declare other conflict foreign short);
  let generated = Query.column table "id" Sql_type.int64 in
  rejects (fun () -> declare table (Query.Key.identity generated) generated Sql_type.int64);
  let set = Query.set key (Query.param short) in
  let large = Query.field (Query.column table "contents" (Sql_type.text ~max_bytes:65536 ())) in
  let two = Query.pair large large in
  rejects (fun () -> Query.insert_if_absent table ~conflict ~params:(Sql_type.scalar short) [set]
    ~returning:(Query.pair two two));
  let rec cycle = set :: cycle in
  rejects (fun () -> Query.insert_if_absent table ~conflict ~params:(Sql_type.scalar short) cycle ~returning:(Query.field key))

let typed_schema () =
  let table = Query.table "items" and same = Query.table "items" and foreign = Query.table "parents" in
  let key = Query.column foreign "id" Sql_type.int64 |> Query.Key.identity in
  let time = Query.column table "floor" Db_time.scalar in
  let owner = Query.column table "owner" Sql_type.int64 in
  let opt = Query.column table "maybe_owner" (Sql_type.option Sql_type.int64) in
  let fk = " REFERENCES \"public\".\"parents\" (\"id\") ON DELETE RESTRICT ON UPDATE RESTRICT NOT DEFERRABLE" in
  let range = " CHECK (\"floor\" BETWEEN 0 AND 253402300799999)" in
  let check definition column =
    Alcotest.(check string) "typed DDL" ("ALTER TABLE \"public\".\"items\" ADD COLUMN " ^ definition)
      (Schema.sql (Schema.add_column same column));
    ignore (Schema.create_table same [column]);
    rejects (fun () -> Schema.add_column foreign column);
    rejects (fun () -> Schema.create_table foreign [column]) in
  let title = Query.column table "title" (Sql_type.text ~max_bytes:8 ()) in
  check "\"title\" TEXT NOT NULL UNIQUE CHECK (octet_length(\"title\") <= 8)" (Schema.key_column (Query.Key.unique title));
  check ("\"owner\" BIGINT NOT NULL" ^ fk) (Schema.reference owner ~parent:key);
  check ("\"maybe_owner\" BIGINT" ^ fk) (Schema.optional_reference opt ~parent:key);
  check ("\"floor\" BIGINT NOT NULL" ^ range) (Schema.time_column time);
  check ("\"floor\" BIGINT NOT NULL DEFAULT 0" ^ range) (Schema.time_column ~initial:`Epoch time);
  check ("\"floor\" BIGINT NOT NULL UNIQUE" ^ range) (Schema.key_column (Query.Key.unique time));
  check "\"owner\" BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY" (Schema.key_column (Query.Key.identity owner));
  rejects (fun () -> Schema.column "floor" Db_time.scalar);
  rejects (fun () -> Schema.column "floor" (Sql_type.option Db_time.scalar));
  let seed = Schema.seed_int64_row same in
  let eight = List.init 8 (fun i -> Query.column table ("n" ^ string_of_int i) Sql_type.int64, Int64.of_int i) in
  Alcotest.(check string) "ordered seed constants"
    "INSERT INTO \"public\".\"items\" (\"n0\", \"n1\", \"n2\", \"n3\", \"n4\", \"n5\", \"n6\", \"n7\") VALUES (0, 1, 2, 3, 4, 5, 6, 7)"
    (Schema.sql (seed eight));
  rejects (fun () -> seed []);
  rejects (fun () -> seed ((owner, 0L) :: eight));
  rejects (fun () -> seed [owner, 0L; Query.column same "owner" Sql_type.int64, 1L]);
  rejects (fun () -> seed [owner, -1L]);
  rejects (fun () -> seed [Query.column foreign "owner" Sql_type.int64, 1L]);
  let rec cycle = (owner, 0L) :: cycle in
  rejects (fun () -> seed cycle)

let membership () =
  let table = Query.table "items" in
  let key = Query.column table "id" Sql_type.int64 in
  let one = Sql_type.scalar Sql_type.int64 in
  let first = Query.left (Query.param Sql_type.int64) and second = Query.right one (Query.param Sql_type.int64) in
  let membership values = Query.one_of key values in
  let select where = Query.select table ~params:(Sql_type.pair one one) (Query.field key)
    ~where ~order_by:[] ~limit:2 in
  let sql = Query.sql (select (membership [second;first])) in
  Alcotest.(check bool) "ordered placeholders" true (String.ends_with ~suffix:"WHERE \"id\" IN ($2, $1) LIMIT 2" sql);
  rejects (fun () -> membership []);
  rejects (fun () -> select (membership [first]));
  let rec cycle = first :: cycle in
  rejects (fun () -> membership cycle);
  let boundary = membership (List.init 64 (fun _ -> first)) in
  rejects (fun () -> Query.and_ boundary Query.all);
  let nullable = Sql_type.option Sql_type.int64 in
  rejects (fun () -> Query.one_of (Query.column table "nullable" nullable) [Query.param nullable]);
  rejects (fun () -> Query.one_of (Query.column table "body" (Sql_type.text ~max_bytes:8 ()))
    [Query.param (Sql_type.text ~max_bytes:16 ())])

let skip_locked_order () =
  let jobs = Query.table "jobs" in
  let id = Query.column jobs "id" Sql_type.int64 in
  let foreign = Query.column (Query.table "archives") "id" Sql_type.int64 in
  let claim order_by = Query.first_available ~table:jobs ~params:Sql_type.unit
      (Query.field id) ~where:Query.all ~order_by in
  ignore (claim [Query.asc id]);
  rejects (fun () -> claim []);
  rejects (fun () -> claim [Query.asc foreign]);
  rejects (fun () -> claim (List.init 33 (fun _ -> Query.asc id)))

let group_limits () =
  let table = Query.table "counts" in
  let id = Query.column table "count" Sql_type.int64 in
  let group by limit = Query.Read.group_count table ~params:Sql_type.unit ~by ~where:Query.all ~limit in
  ignore (group (Query.field id) 1000);
  rejects (fun () -> group (Query.field id) 0);
  rejects (fun () -> group (Query.field id) 1001);
  rejects (fun () -> group (Query.pair (Query.field id) (Query.field id)) 1);
  rejects (fun () -> group (Query.field (Query.column (Query.table "other") "n" Sql_type.int64)) 1);
  let other = Query.column (Query.table "other") "n" Sql_type.int64 in
  rejects (fun () -> Query.Read.count_column table ~params:Sql_type.unit ~column:other ~distinct:true ~where:Query.all);
  rejects (fun () -> Query.field_as id ~alias:"invalid label");
  let labeled = Query.field_as id ~alias:"selected" in
  let grouped = Query.group_count table ~params:Sql_type.unit ~by:labeled ~where:Query.all ~limit:2 in
  let having = Query.group_count_having table ~params:(Sql_type.scalar Sql_type.int64) ~by:labeled
      ~where:Query.all ~comparison:`Ne ~threshold:(Query.param Sql_type.int64) ~limit:1 in
  assert (String.ends_with ~suffix:(" HAVING pg_catalog.count(*) <> $1 ORDER BY " ^
    Query.Adapter.table_sql table ^ ".\"count\" ASC NULLS LAST LIMIT 1") (Query.sql having));
  let projection = Sql_type.Adapter.projection Sql_type.int64 {|"count"|} in
  assert (String.starts_with ~prefix:("SELECT " ^ projection ^ {| AS "selected", pg_catalog.count(*)|}) (Query.sql grouped));
  let wide = Query.field (Query.column table "s" (Sql_type.text ~max_bytes:65536 ())) in
  rejects (fun () -> group wide 4);
  let stmt = Query.group_count table ~params:Sql_type.unit ~by:(Query.field id) ~where:Query.all ~limit:2 in
  assert (String.ends_with ~suffix:{|GROUP BY "public"."counts"."count" ORDER BY "public"."counts"."count" ASC NULLS LAST LIMIT 2|} (Query.sql stmt))

let aggregate_shapes () =
  let table = Query.table "customers" in
  let scalar = Sql_type.text ~max_bytes:24 () in
  let where = Query.equal (Query.column table "name" scalar) (Query.param scalar) in
  let params = Sql_type.scalar scalar in
  let count = Query.count table ~params ~where in
  let exists = Query.exists table ~params ~where in
  Alcotest.(check string) "count binds the literal"
    {|SELECT pg_catalog.count(*) FROM "public"."customers" WHERE "name" = $1|} (Query.sql count);
  Alcotest.(check string) "existence binds the literal"
    {|SELECT EXISTS (SELECT 1 FROM "public"."customers" WHERE "name" = $1)|} (Query.sql exists);
  rejects (fun () -> Query.Read.exists (Query.table "other") ~params ~where);
  rejects (fun () -> Query.Read.count table ~params:(Sql_type.scalar (Sql_type.text ~max_bytes:25 ())) ~where);
  rejects (fun () -> Query.count table ~params ~where:Query.all)

let integer_aggregate_shapes () =
  let table = Query.table "readings" and other = Query.table "other" in
  let value = Query.column table "value" Sql_type.int64 in
  let column = Query.Integer.required Int64 value in
  let filter = Query.compare_value value Query.Ge (Query.param Sql_type.int64) in
  let params = Sql_type.scalar Sql_type.int64 in
  let sum = Query.sum table ~params ~where:filter ~column in
  let routed_avg = Query.Read.avg table ~params ~where:filter ~column in
  let module A = Query.Adapter in
  let avg = A.read_statement routed_avg in
  List.iter (fun query ->
    assert (A.sources query = [table] && not (A.is_mutation query));
    assert (String.ends_with ~suffix:{|FROM "public"."readings" WHERE "value" >= $1|} (Query.sql query))) [sum;avg];
  rejects (fun () -> Query.sum other ~params ~column ~where:filter);
  let other_filter = Query.is_null (Query.column other "value" (Sql_type.option Sql_type.int64)) in
  rejects (fun () -> Query.avg table ~params:Sql_type.unit ~column ~where:other_filter);
  let short = Sql_type.text ~max_bytes:8 () and long = Sql_type.text ~max_bytes:9 () in
  let name = Query.column table "name" short in
  let where = Query.equal name (Query.param short) in
  rejects (fun () -> Query.Read.avg table ~params:(Sql_type.scalar long) ~column ~where)

let () = Alcotest.run "typed queries" ["builders", [
  Alcotest.test_case "named typed parameters" `Quick named_parameters;
  Alcotest.test_case "typed group shape and budgets" `Quick group_limits;
  Alcotest.test_case "aggregate statement shapes and bindings" `Quick aggregate_shapes;
  Alcotest.test_case "integer aggregates preserve typed scope and bindings" `Quick integer_aggregate_shapes;
  Alcotest.test_case "bounded non-null membership" `Quick membership;
  Alcotest.test_case "queue selection requires bounded same-table order" `Quick skip_locked_order;
  Alcotest.test_case "checked epoch and span" `Quick time_bounds;
  Alcotest.test_case "bounded time predicate" `Quick time_predicate;
  Alcotest.test_case "exact conflict assignment" `Quick exact_conflict;
  Alcotest.test_case "owned columns and bounded seed" `Quick typed_schema;
  Alcotest.test_case "locked projection validates table, width and two-row budget" `Quick locked_budget;
  Alcotest.test_case "bounded UTF-8 scalar and cursor contract" `Quick text_contract;
  Alcotest.test_case "signed INTEGER cursor and descriptor contract" `Quick integer_contract;
  Alcotest.test_case "JSONB executable and historical cursor bindings" `Quick jsonb_cursor_binding;
  Alcotest.test_case "identifier boundary" `Quick identifiers;
  Alcotest.test_case "typed parameter composition" `Quick queries;
  Alcotest.test_case "column and parameter descriptors must match" `Quick rejects_mismatched_column_params;
  Alcotest.test_case "every reference must match its declared slot" `Quick rejects_mismatched_declared_params;
  Alcotest.test_case "nested nullable scalars are rejected" `Quick rejects_nested_options;
  Alcotest.test_case "distinguishes mutations from reads" `Quick classifies_mutations;
  Alcotest.test_case "invalid query shapes and budgets" `Quick invalid_queries;
  Alcotest.test_case "predicate leaf budget counts shared subtrees" `Quick predicate_limits;
  Alcotest.test_case "ordering budget bounds traversal" `Quick ordering_limits;
  Alcotest.test_case "schema constraints" `Quick schema
]]
