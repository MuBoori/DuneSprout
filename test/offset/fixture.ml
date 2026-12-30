open Framework_db
module P = Postgres
module Q = Query
module N = Q.Pagination
module S = Sql_type

let get = function Ok value -> value | Error error -> failwith (Error.message error)
let request page per_page = get (N.request ~page ~per_page)
let declare table direction =
  let id = Q.column table "id" S.int64 and score = Q.column table "score" S.int64 in
  let owner = Q.column table "owner_id" S.int64 in
  let value = Q.column table "value" (S.option (S.text ~max_bytes:64 ())) in
  N.select ~params:(S.scalar S.int64) (Q.field value) ~where:(Q.equal owner (Q.param S.int64))
    ~sort:score ~tie:(Q.Key.identity id) ~direction
let layout = declare (Q.table "offset_items") Ascending
let snapshot = declare (Q.table "offset_snapshot") Ascending

let alias_ordering session =
  let table = Q.table "offset_aliases" in
  let payload = Q.column table "payload" (S.text ~max_bytes:4 ()) in
  let tie = Q.Key.identity (Q.column table "sort_key" S.int64) in
  List.iter (fun (direction,first,last) ->
    List.iter (fun name ->
      let sort = Q.column table name S.int64 in
      let payload = Q.field_as payload ~alias:name in
      let layout = N.select ~params:S.unit payload ~where:Q.all ~sort ~tie ~direction in
      List.iter (fun (number,expected) ->
        let req = request number 2 in
        let actual = (get (P.paginate session layout () req)).page.items in
        if actual <> expected then failwith (Printf.sprintf "counted sort %s page %d: expected %s, received %s"
          name number (String.concat "," expected) (String.concat "," actual));
        assert ((get (P.simple_paginate session layout () req)).items = expected))
        [1,first;2,last];
      let keyset = Q.Keyset.select ~params:S.unit payload ~where:Q.all ~sort ~tie ~direction ~size:2 in
      let head = get (P.page session keyset ()) in
      assert (head.items = first);
      assert ((get (P.page ~after:(Option.get head.next) session keyset ())).items = last))
      ["v0";"left"])
    [Q.Keyset.Ascending,["z";"a"],["m";"b"]; Descending,["b";"m"],["a";"z"]]

let () = Eio_main.run @@ fun env ->
  let cfg = get (P.Config.runtime ~uri:(Sys.getenv "FRAMEWORK_TEST_APP_URI") ()) in
  get (P.with_pool ~stdenv:(env :> Caqti_eio.stdenv) cfg (fun pool ->
    match Sys.argv.(1) with
    | "aliases" -> P.use pool (fun session -> alias_ordering session; Ok ())
    | "snapshot" -> P.use pool (fun s ->
        let page = get (P.paginate s snapshot 7L (request 1 2)) in
        assert (page.total = 4L && page.page.items = [None;Some "second"]);
        let next = get (P.paginate s snapshot 7L (request 1 2)) in
        assert (next.total = 5L && next.page.items = [Some "new";None]); Ok ())
    | "simple" -> P.use pool (fun s ->
        let page = get (P.simple_paginate s layout 7L (request 2 2)) in
        assert (page.items = [Some "third";None] && not page.has_more && page.next_page = None); Ok ())
    | "ordinary" ->
        List.iter (fun (page,per_page) -> assert (N.request ~page ~per_page = Error Error.Invalid_data))
          [0,1;1,0;10001,1;1,101;max_int,max_int;min_int,min_int];
        P.use pool (fun s ->
          let first = get (P.paginate s layout 7L (request 1 2)) in
          assert (first.total = 4L && first.last_page = 2L);
          assert (first.page.items = [None;Some "second"] && first.page.next_page = Some 2);
          assert (first.page.previous_page = None && first.page.has_more);
          let outside = get (P.paginate s layout 7L (request 10000 100)) in
          assert (outside.total = 4L && outside.last_page = 1L && outside.page.items = []);
          assert (outside.page.previous_page = Some 9999 && outside.page.next_page = None);
          let empty = get (P.paginate s layout 99L (request 1 1)) in
          assert (empty.total = 0L && empty.last_page = 1L && empty.page.items = []);
          let cap = get (P.paginate s layout 10L (request 10000 1)) in
          assert (cap.total = 10001L && cap.last_page = 10001L && cap.page.has_more && cap.page.next_page = None);
          let table = Q.table "offset_items" in
          let id = Q.column table "id" S.int64 in
          let wide = N.select ~params:S.unit (Q.field (Q.column table "value" (S.text ~max_bytes:65536 ())))
              ~where:Q.all ~sort:id ~tie:(Q.Key.identity id) ~direction:Ascending in
          assert (P.paginate s wide () (request 1 4) = Error Error.Invalid_data);
          assert (P.simple_paginate s wide () (request 1 3) = Error Error.Invalid_data);
          let escaped = get (P.Unit_of_work.run (P.unit_of_work pool) (fun work ->
            P.Work.with_access ~pool work (fun access ->
              let counted = get (P.Work.paginate access layout 7L (request 2 2)) in
              let simple = get (P.Work.simple_paginate access layout 7L (request 2 2)) in
              assert (simple = counted.page);
              Ok access))) in
          assert (P.Work.paginate escaped wide () (request 1 4) = Error Error.Closed);
          let reverse = declare (Q.table "offset_items") Descending in
          let page = get (P.simple_paginate s reverse 7L (request 1 2)) in
          assert (page.items = [None;Some "third"] && page.next_page = Some 2);
          Ok ())
    | _ -> failwith "invalid fixture mode"))
