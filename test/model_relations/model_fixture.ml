open Framework_db
module R=Relation
module Pg=Postgres.Relations
module Q=Query
module S=Sql_type
type author
type book
type bio
type credit
type event
type target = Author of int64 | Book of string
let authors=Q.table "relation_authors"
let books=Q.table "relation_books"
let bios=Q.table "relation_bios"
let id t=Q.column t "id" S.int64
let key t=Q.Key.identity (id t)
let fk t=Q.column t "author_id" (S.option S.int64)
let title=Q.column books "title" (S.text ~max_bytes:24 ())
let author : author R.model=R.public (key authors)
let book : book R.model=R.public (key books)
let bio : bio R.model=R.public (key bios)
let library=R.optional ~name:"relation_book_owner" ~child:book (fk books) ~parent:author
let bio_owner=R.optional ~name:"relation_bio_owner" ~child:bio (fk bios) ~parent:author
let biography=R.unique ~name:"relation_unique_bio" bio_owner
let books_of=R.has_many library ~limit:2 (Q.field_as title ~alias:"f0")
let author_of=R.belongs_to library (Q.field (id authors))
let bio_of=R.has_one biography (Q.field (id bios))
let credits=Q.table "relation_credits"
let credit : credit R.model=R.public (key credits)
let credited=R.required ~name:"credit_author" ~child:credit (Q.column credits "author_id" S.int64) ~parent:author
let volume=R.required ~name:"credit_book" ~child:credit (Q.column credits "book_id" S.int64) ~parent:book
let pairing=R.junction ~name:"credit_pair" ~source:credited ~target:volume
let contributors=R.many_to_many (R.reverse pairing) ~limit:2 ~pivot:(Q.field (Q.column credits "position" S.int64)) (Q.field (id authors))
let collaborations=R.many_to_many pairing ~limit:1 ~pivot:(Q.field (Q.column credits "position" S.int64)) (Q.field title)
let events=Q.table "relation_events"
let event : event R.model=R.public (key events)
let author_target=R.optional ~name:"event_author" ~child:event (fk events) ~parent:author
let book_target=R.optional ~name:"event_book" ~child:event (Q.column events "book_id" (S.option S.int64)) ~parent:book
let tagged=R.discriminator ~source:event (Q.column events "kind" (S.text ~max_bytes:16 ()))
let author_case=R.case tagged ~tag:"author" author_target (Q.field (id authors)) ~inject:(fun item->Author item.value)
let book_case=R.case tagged ~tag:"book" book_target (Q.field title) ~inject:(fun item->Book item.value)
let targets=R.polymorphic [author_case;book_case]
let book_events=R.matching_children targets ~tag:"book" book_target ~limit:2 (Q.field (id events))
let models=[R.Model author;R.Model book;R.Model bio;R.Model credit;R.Model event]
let ids=List.map (R.key author)
let ( let* )=Result.bind
let ok=function Ok x->x | Error e->failwith (Error.message e)
let pages a=
  let* rows=Pg.eager a books_of (ids [2L;1L;5L;3L]) in
  match rows with
  | [(_,second);(_,first);(_,missing);(_,empty)] ->
      assert (List.map (fun (x:(_,_) R.item)->x.value) first.items=["first";"second"] && first.has_more);
      assert (List.map (fun (x:(_,_) R.item)->x.value) second.items=["other"] && not second.has_more);
      assert (missing.items=[] && empty.items=[] && not empty.has_more);
      Ok (List.map (fun (x:(_,_) R.item)->x.key) (first.items@second.items))
  | _->failwith "input order"
let run pool =
  let reader=ok (Pg.bind ~pool models) in
  let key_for=R.key author in
  let captured=ref (fun () -> Ok []) in
  let children=ok (Pg.read ~max_queries:3 reader (fun a->
    captured := (fun ()->Pg.eager a books_of []);
    let* empty=Pg.eager a books_of [] in assert (empty=[]);
    let* children=pages a in
    let* owners=Pg.eager a author_of children in
    assert (List.map (fun (_,v)->Option.map (fun (i:(_,_) R.item)->i.value) v) owners=[Some 1L;Some 1L;Some 2L]);
    let* bios=Pg.eager a bio_of (ids [1L;2L]) in
    assert (List.map (fun (_,v)->Option.is_some v) bios=[true;false]);
    let* used=Pg.queries_used a in assert (used=3); Ok children)) in
  assert (!captured ()=Error Error.Closed);
  assert (Pg.read ~max_queries:1 reader (fun a->
    let* _=Pg.load a books_of (key_for 1L) in Pg.load a books_of (key_for 2L))=Error Error.Busy);
  assert (Pg.read ~max_queries:1 reader (fun a->Pg.eager a books_of (ids [1L;1L]))=Error Error.Invalid_data);
  assert (Pg.read ~max_queries:1 reader (fun a->Pg.eager a books_of (ids (List.init 33 Int64.of_int)))=Error Error.Invalid_data);
  let incomplete=ok (Pg.bind ~pool [R.Model author]) in
  assert (Pg.read ~max_queries:1 incomplete (fun a->Pg.load a books_of (key_for 1L))=Error Error.Invalid_config);
  let separate=ok (Pg.bind ~pool models) in
  assert (Pg.read ~max_queries:1 separate (fun a->Pg.eager a author_of children)=Error Error.Invalid_data);
  let* ()=Pg.read ~max_queries:4 reader (fun a->
    let* reverse=Pg.load a contributors (R.key book 2L) in
    assert (List.map (fun row->row.R.value) reverse.items=[1L,13L]);
    let* found=Pg.eager a collaborations (ids [1L;2L]) in
    let pages=List.map snd found in
    assert (List.map (fun p->List.map (fun x->x.R.value) p.R.items) pages=[[("first",8L)];[]]);
    assert (List.map (fun p->p.R.has_more) pages=[true;false]);
    let* totals=Pg.eager a (R.count collaborations) (ids [1L;2L;8L]) in
    assert (List.map snd totals=[2L;0L;0L]);
    let* direct=Pg.load a (R.count books_of) (key_for 1L) in assert (direct=3L);Ok ()) in
  let without_pivot=ok (Pg.bind ~pool [R.Model author;R.Model book]) in
  assert (Pg.read ~max_queries:1 without_pivot (fun a->Pg.load a collaborations (key_for 1L))=Error Error.Invalid_config);
  let keys=List.map (R.key event) [2L;1L;3L;4L;5L;6L] in
  let* ()=Pg.read ~max_queries:3 reader (fun a->
    let* targets=Pg.polymorphic a targets keys in
    assert (List.map snd targets=[Some (Book "second");Some (Author 1L);None;None;None;None]);
    let* events=Pg.load a book_events (R.key book 2L) in
    assert (List.map (fun item->item.R.value) events.items=[2L]);
    Ok ()) in
  assert (Pg.read ~max_queries:1 reader (fun a->Pg.polymorphic a targets keys)=Error Error.Busy);
  let partial=ok (Pg.bind ~pool [R.Model event;R.Model author]) in
  assert (Pg.read ~max_queries:2 partial (fun a->Pg.polymorphic a targets keys)=Error Error.Invalid_config);
  (match R.polymorphic [book_case;book_case] with exception Invalid_argument _->() | _->failwith "duplicate tag");
  let nested = ref (fun ()->()) in
  let projecting=R.case tagged ~tag:"author" author_target (Q.field (id authors)) ~inject:(fun row->
    !nested (); Author row.value) in
  let reentrant=R.polymorphic [projecting;book_case] in
  let result=Pg.read ~max_queries:2 reader (fun a->
    nested := (fun ()->assert (Pg.load a books_of (R.key author 1L)=Error Error.Concurrent_use));
    Pg.polymorphic a reentrant [R.key event 1L]) in
  assert (result=Error Error.Rollback_only);
  let* orphan=Pg.read ~max_queries:1 reader (fun a->Pg.load a author_of (R.key book 4L)) in
  assert (Option.is_none orphan); Ok ()
let compare_queries pool =
  let* binding = Pg.bind ~pool models in
  let parents = ids [1L;2L;3L;5L] in
  let* eager = Pg.read ~max_queries:1 binding (fun access ->
    let* groups = Pg.eager access books_of parents in
    let* used = Pg.queries_used access in
    assert (used=1);
    Ok (List.map snd groups)) in
  let* separate = Pg.read ~max_queries:4 binding (fun access ->
    let rec load acc = function
      | [] -> Ok (List.rev acc)
      | key::rest ->
          let* page = Pg.load access books_of key in
          load (page::acc) rest in
    let* pages = load [] parents in
    let* used = Pg.queries_used access in
    assert (used=4);
    Ok pages) in
  let values page = page.R.has_more, List.map (fun row -> row.R.value) page.items in
  assert (List.map values eager = List.map values separate);
  Ok ()

let filter_parents pool =
  let text = S.text ~max_bytes:24 () in
  let scalar = S.scalar S.int64 in
  let params = S.pair scalar (S.scalar text) in
  let where = Q.compare_value (id authors) Ge (Q.left (Q.param S.int64)) in
  let child_where = Q.equal title (Q.right scalar (Q.param text)) in
  let parent = R.soft_delete ~history:(Schema.Model_v1.declare_soft_delete authors) author in
  let child = R.soft_delete ~history:(Schema.Model_v1.declare_soft_delete books) book in
  let link = R.optional ~name:"relation_book_owner" ~child (fk books) ~parent in
  let build f = f link ~params (Q.field (id authors)) ~where ~child_where ~limit:10 in
  let present = build R.where_has and absent = build R.where_doesnt_have in
  let reader = ok (Pg.bind ~pool [R.Model parent;R.Model child]) in
  let run selection filter expected =
    Pg.read ~max_queries:1 reader (fun access ->
      let* rows = Pg.select_parents access selection filter in
      assert (List.map (fun row -> R.id row.R.key,row.value) rows = expected);
      let* used = Pg.queries_used access in
      assert (used=1);
      Ok ()) in
  let* () = run present (1L,"first") [1L,1L] in
  let* () = run present (2L,"first") [] in
  let* () = run present (1L,"second") [] in
  let* () = run absent (1L,"other") [1L,1L] in
  let* () = run absent (1L,"orphan") [1L,1L;2L,2L] in
  let* () = run present (1L,"x' OR true --") [] in
  let required = R.where_has credited ~params:scalar (Q.field (id authors)) ~where:Q.all
    ~child_where:(Q.equal (Q.column credits "position" S.int64) (Q.param S.int64)) ~limit:1 in
  let complete = ok (Pg.bind ~pool models) in
  let* () = Pg.read ~max_queries:1 complete (fun access ->
    let* rows = Pg.select_parents access required 13L in
    assert (List.map (fun row -> row.R.value) rows = [1L]);
    Ok ()) in
  let incomplete = ok (Pg.bind ~pool [R.Model parent]) in
  assert (Pg.read ~max_queries:1 incomplete (fun access ->
    let result = Pg.select_parents access present (1L,"first") in
    assert (Pg.queries_used access=Ok 0);
    result) = Error Error.Invalid_config);
  assert (Pg.read ~max_queries:1 reader (fun access ->
    let* _ = Pg.select_parents access present (1L,"first") in
    Pg.select_parents access absent (1L,"other")) = Error Error.Busy);
  let* keys = Pg.read ~max_queries:1 reader (fun access ->
    let* rows = Pg.select_parents access present (1L,"first") in
    Ok (List.map (fun row->row.R.key) rows)) in
  let separate = ok (Pg.bind ~pool [R.Model parent;R.Model child]) in
  assert (Pg.read ~max_queries:1 separate (fun access ->
    Pg.eager access (R.has_many link ~limit:2 (Q.field title)) keys) = Error Error.Invalid_data);
  Ok ()

let filter_thresholds pool =
  let parent = R.soft_delete ~history:(Schema.Model_v1.declare_soft_delete authors) author in
  let child = R.soft_delete ~history:(Schema.Model_v1.declare_soft_delete books) book in
  let reference = R.optional ~name:"relation_book_owner" ~child (fk books) ~parent in
  let binding = ok (Pg.bind ~pool [R.Model parent;R.Model child]) in
  let operations = [`Eq; `Ne; `Lt; `Le; `Gt; `Ge] in
  let thresholds = [0;1;2;3;4;1000] in
  let profiles = [1L,[1L,3;2L,1;4L,0]; 5L,[1L,1;2L,1;4L,0]] in
  let expected comparison n found = match comparison with
    | `Eq -> found=n | `Ne -> found<>n | `Lt -> found<n
    | `Le -> found<=n | `Gt -> found>n | `Ge -> found>=n in
  let params = S.scalar S.int64 in
  let child_where = Q.compare_value (id books) Ge (Q.param S.int64) in
  List.iter (fun comparison -> List.iter (fun count ->
    let selector = R.where_has_count ~comparison ~count reference ~params (Q.field (id authors))
      ~where:Q.all ~child_where ~limit:10 in
    List.iter (fun (minimum,rows) ->
      let oracle = List.filter_map (fun (id,found) -> if expected comparison count found then Some id else None) rows in
      ok (Pg.read ~max_queries:1 binding (fun access ->
        let* found = Pg.select_parents access selector minimum in
        assert (List.map (fun row -> R.id row.R.key) found = oracle);
        let* used = Pg.queries_used access in
        assert (used=1);
        Ok ()))) profiles) thresholds) operations;
  let incomplete = ok (Pg.bind ~pool [R.Model parent]) in
  let constant = R.where_has_count ~comparison:`Ge ~count:0 reference ~params (Q.field (id authors))
    ~where:Q.all ~child_where ~limit:10 in
  assert (Pg.read ~max_queries:1 incomplete (fun access ->
    let result = Pg.select_parents access constant 1L in
    assert (Pg.queries_used access=Ok 0);
    result) = Error Error.Invalid_config);
  let required = R.where_has_count ~comparison:`Eq ~count:2 credited ~params:S.unit (Q.field (id authors))
    ~where:Q.all ~child_where:Q.all ~limit:10 in
  let complete = ok (Pg.bind ~pool models) in
  Pg.read ~max_queries:1 complete (fun access ->
    let* found = Pg.select_parents access required () in
    assert (List.map (fun row -> row.R.value) found = [1L]);
    Ok ())

let () =
  if Sys.argv.(1)="constraints" then
    List.iter (fun a->print_endline (Schema.sql a^";")) [Schema.Foreign_key.add (R.foreign_key library);Schema.Foreign_key.add (R.foreign_key bio_owner);Schema.Unique.add (R.uniqueness biography);
      Schema.Foreign_key.add (R.foreign_key credited);Schema.Foreign_key.add (R.foreign_key volume);
      Schema.Unique.add (R.junction_unique pairing);Schema.Foreign_key.add (R.foreign_key author_target);
      Schema.Foreign_key.add (R.foreign_key book_target)]
  else Eio_main.run @@ fun env->
    let c=ok (Postgres.Config.runtime ~uri:(Sys.getenv "FRAMEWORK_TEST_APP_URI") ()) in
    ok (Postgres.with_pool ~stdenv:(env:>Caqti_eio.stdenv) c (fun pool->
      if Sys.argv.(1)="thresholds" then filter_thresholds pool
      else if Sys.argv.(1)="filter" then filter_parents pool
      else if Sys.argv.(1)="compare-queries" then compare_queries pool
      else if Sys.argv.(1)="duplicate" then (
        let reader=ok (Pg.bind ~pool models) in
        assert (Pg.read ~max_queries:1 reader (fun a->Pg.load a bio_of (R.key author 1L))=Error Error.Invalid_data);
        Ok ()) else run pool))
