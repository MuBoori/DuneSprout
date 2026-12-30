open Framework_db
module Q = Query
module S = Sql_type
module P = Postgres

let ( let* ) = Result.bind
let ok = function Ok value -> value | Error error -> failwith (Error.message error)
let json text = ok (Jsonb.of_string text)
let key text = ok (Jsonb.key_of_string text)
let hostile = {|key"') OR TRUE --|}
let source = {| { "nested": {"n":12345678901234567890123.500}, "key\"') OR TRUE --": true, "text":"λ O'Brien \\ home" } |}
let default = {|{ "x":"λ O'Brien \\ home" }|}
let table = Q.table "test_jsonb"
let id = Q.column table "id" S.int64
let json_type = S.jsonb ~max_bytes:256 ()
let document = Q.column table "document" json_type
let optional_type = S.option json_type
let optional = Q.column table "optional" optional_type
let source_column = Q.Jsonb.required document
let id_key = Q.Key.identity id
let document_params = S.scalar json_type
let key_params = S.scalar S.json_key
let id_params = S.scalar S.int64

let legacy = Q.table "legacy_jsonb"
let legacy_id = Q.column legacy "id" S.int64
let legacy_document = Q.column legacy "document" json_type
let legacy_read = Q.Read.find legacy ~params:id_params
    (Q.field legacy_document) ~where:(Q.equal legacy_id (Q.param S.int64))
let minimum_optional = Q.extreme_optional table ~params:S.unit ~column:optional ~which:Minimum ~where:Q.all
let maximum_since = Q.extreme table ~params:id_params ~column:document ~which:Maximum
  ~where:(Q.compare_value id Ge (Q.param S.int64))
let schema =
  [Schema.create_table table [Schema.key_column id_key;
      Schema.Default.column document (json default); Schema.column "optional" optional_type];
   Schema.Check.add (Schema.Check.make ~name:"optional_not_true"
      (Schema.Check.or_ (Schema.Check.is_null optional)
        (Schema.Check.value optional Ne (Some (json "true")))))]

let rows params where = Q.Read.select table ~params (Q.field id) ~where ~order_by:[Q.asc id] ~limit:16
let by_key = rows key_params (Q.Jsonb.has_key source_column (Q.param S.json_key))
let contains = Q.Jsonb.contains source_column (Q.param json_type)
let contained = rows document_params (Q.Jsonb.contained_by source_column (Q.param json_type))
let contained_by = rows document_params contains
let equals = rows document_params (Q.equal document (Q.param json_type))
let by_optional_key = rows key_params (Q.Jsonb.has_key (Q.Jsonb.optional optional) (Q.param S.json_key))
let by_optional_doc = rows document_params (Q.Jsonb.contains (Q.Jsonb.optional optional) (Q.param json_type))
let sql_null = rows S.unit (Q.is_null optional)
let projection = Q.Read.find table ~params:id_params
    (Q.pair (Q.field document) (Q.field optional)) ~where:(Q.equal id (Q.param S.int64))
let insert = Q.insert table ~params:(S.pair document_params (S.scalar optional_type))
    [Q.set document (Q.left (Q.param json_type));
     Q.set optional (Q.right document_params (Q.param optional_type))]
    ~returning:(Q.field id)
let update = Q.update table ~params:(S.pair document_params id_params)
    [Q.set document (Q.left (Q.param json_type))]
    ~where:(Q.equal id (Q.right document_params (Q.param S.int64)))
let page = Q.Keyset.select ~params:document_params (Q.field id) ~where:contains
    ~sort:document ~tie:id_key ~direction:Ascending ~size:1

module Versioned = struct
  module V = Versioned_model
  type document
  let table = Q.table "versioned_jsonb"
  let id = Q.Key.identity (Q.column table "id" S.int64)
  let body = Q.column table "body" optional_type
  let history = Schema.Model_v1.declare table
  let model : document Relation.model = Relation.public id
  let declaration () = V.declare model ~history ~field:body
  let schema = Schema.Model_v1.authority @ [
    Schema.create_table table (Schema.key_column id :: Schema.column "body" optional_type :: Schema.Model_v1.columns history);
    Schema.Model_v1.track history;
    Schema.Model_v1.read_grant ~login:"framework_app" history]
  let read pool key =
    let* repo = P.Versioned.bind ~pool (declaration ()) in
    P.Versioned.find repo (Relation.key model key)
  let run pool =
    let* repo = P.Versioned.bind ~pool (declaration ()) in
    let create value =
      let* event = P.Versioned.mutate repo (V.Create value) in
      match event with V.Created row -> Ok row | _ -> Error Error.Invalid_data in
    let* row = create (Some (json {| { "score": 1.500, "mode":"equivalent" } |})) in
    assert (V.value row = Some (json {|{"mode": "equivalent", "score": 1.5}|}));
    assert (V.revision_number (V.revision row) = 1L);
    let* none = create None in
    assert (V.value none = None);
    let* json_null = create (Some (json "null")) in
    assert (V.value json_null = Some (json "null"));
    let* event = P.Versioned.mutate repo (V.Replace (none,Some (json "null"))) in
    let updated = match event with V.Replaced (_,current) -> current | _ -> failwith "expected update" in
    assert (V.value updated = Some (json "null") && V.revision_number (V.revision updated) = 2L);
    assert (P.Versioned.mutate repo (V.Replace (updated,Some (json {|{"mode":"tamper"}|}))) = Error Error.Conflict);
    assert (P.Versioned.find repo (V.key updated) = Ok (Some updated));
    assert (P.Versioned.mutate repo (V.Create (Some (json {|{"mode":"tamper"}|}))) = Error Error.Conflict);
    assert (P.Versioned.mutate repo (V.Create (Some (json {|{"mode":"erase"}|}))) = Error Error.Conflict);
    print_endline "Versioned JSONB receipts survived normalization and rejected trigger changes, with SQL and JSON null kept separate.";
    Ok ()
end

let run env =
  let config = ok (P.Config.runtime ~uri:(Sys.getenv "FRAMEWORK_TEST_APP_URI") ()) in
  ok (P.with_pool ~stdenv:(env :> Caqti_eio.stdenv) config (fun pool ->
    let* () = P.use pool (fun session ->
      let fetch id =
        let* row = P.find_opt session (Q.Adapter.read_statement projection) id in
        match row with Some value -> Ok value | None -> Error Error.Not_found in
      let* original = fetch 1L in
      assert (snd original = None && fst original = json {|{"x": "λ O'Brien \\ home"}|});
      assert (Jsonb.to_string (json source) = source);
      let* a = P.find session insert (json source, Some (json "null")) in
      let* b = P.find session insert (json {|["tag","λ"]|}, Some (json {|{"active":true}|})) in
      let* c = P.find session insert (json {|{"nested":{"n":12345678901234567890123.5},"tag":true}|}, None) in
      let* normalized, optional = fetch a in
      assert (optional = Some (json "null") && Jsonb.to_string normalized <> source);
      let collect query = P.collect session (Q.Adapter.read_statement query) in
      assert (collect by_key (key hostile) = Ok [a]);
      assert (collect by_key (key {|') OR TRUE --|}) = Ok []);
      assert (collect by_key (key "tag") = Ok [b;c]);
      assert (collect by_optional_key (key "active") = Ok [b]);
      assert (collect by_optional_doc (json "null") = Ok [a]);
      assert (collect sql_null () = Ok [1L;c]);
      assert (collect equals (json source) = Ok [a]);
      assert (collect contained (json {|["tag","λ","tail"]|}) = Ok [b]);
      let filter = json {|{"nested":{"n":12345678901234567890123.500000}}|} in
      assert (collect contained_by filter = Ok [a;c]);
      let* first = P.page session page filter in
      let next = Option.get first.next in
      let* second = P.page ~after:next session page filter in
      assert (List.sort Int64.compare (first.items @ second.items) = [a;c] && second.next=None);
      assert (P.page ~after:next session page (json {|{ "nested":{"n":12345678901234567890123.500000}}|}) =
        Error Error.Invalid_data);
      let* context = Q.Adapter.cursor_context page filter in
      let* other = Q.Adapter.cursor_context page (json {|{ "nested":{"n":12345678901234567890123.500000}}|}) in
      assert (context <> other);
      let* changed = P.exec session update (json {|{"valid":true}|},a) in
      assert (changed = 1 && collect by_key (key hostile) = Ok [] && collect by_key (key "valid") = Ok [a]);
      assert (P.find session minimum_optional () = Ok (Some (json "null")));
      let* numeric_start = P.find session insert (json "2",None) in
      let* _ = P.find session insert (json "10",None) in
      assert (P.find session maximum_since numeric_start = Ok (Some (json "10")));
      let encoded = Q.sql (Q.Adapter.read_statement by_key) in
      assert (String.contains encoded '$' && not (String.contains encoded ';') && String.ends_with ~suffix:" LIMIT 16" encoded);
      Ok ()) in
    let oversized = json ("\"" ^ String.make 300 'x' ^ "\"") in
    assert (P.use pool (fun session -> P.find session insert (oversized,None)) = Error Error.Invalid_data);
    List.iter (fun id ->
      assert (P.use pool (fun session -> P.find_opt session (Q.Adapter.read_statement legacy_read) id) =
        Error Error.Invalid_data)) [1L;2L];
    print_endline "Verified PostgreSQL JSONB defaults, protected predicates, exact decimals, SQL NULL, bounded wire and cursor filters.";
    let* () = Versioned.run pool in
    assert (Versioned.read pool 1L = Error Error.Invalid_data);
    assert (Versioned.read pool 2L = Error Error.Invalid_data);
    Ok ()))

let () = if Sys.argv.(1)="schema" then
  List.iter (fun action -> print_endline (Schema.sql action ^ ";")) (schema @ Versioned.schema)
else Eio_main.run run
