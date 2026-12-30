open Framework_db
module P = Postgres
module Q = Query
module Url = Framework_core.Safe_url
module Http = Framework_http.Http
module View = Framework_view.View
module Links = Pagination_links

let db = function Ok value -> value | Error e -> failwith (Error.message e)
let get = function Ok value -> value | Error _ -> failwith "unexpected route or link error"

let routes =
  let reports = get (Http.public_get ~name:"reports" ~path:(get (Url.of_string "/reports"))
      ~reason:"Public synthetic reports") in
  get (Http.create [Http.route reports (fun () () -> Http.text "reports")])

let string = Url.to_string
let check expected link = assert (Option.map string link = expected)

let () = Eio_main.run @@ fun env ->
  let base = Option.get (Http.url_for_get routes ~name:"reports") in
  assert (Http.url_for_get routes ~name:"missing" = None);
  let table = Q.table "offset_items" in
  let id = Q.column table "id" Sql_type.int64 in
  let owner = Q.column table "owner_id" Sql_type.int64 in
  let reports = Q.Pagination.select ~params:(Sql_type.scalar Sql_type.int64) (Q.field id)
      ~where:(Q.equal owner (Q.param Sql_type.int64)) ~sort:id ~tie:(Q.Key.identity id)
      ~direction:Ascending in
  let cfg = db (P.Config.runtime ~uri:(Sys.getenv "FRAMEWORK_TEST_APP_URI") ()) in
  db (P.with_pool ~stdenv:(env :> Caqti_eio.stdenv) cfg (fun pool -> P.use pool (fun session ->
    let request page per_page = db (Q.Pagination.request ~page ~per_page) in
    let counted owner page size = db (P.paginate session reports owner (request page size)) in
    let first_result = counted 7L 1 2 in
    let first = get (Links.counted ~base first_result) in
    assert (string first.first = "/reports?page=1&per_page=2" && first.current = first.first);
    check None first.previous;
    check (Some "/reports?page=2&per_page=2") first.next;
    assert (first.next = first.last);
    let html = View.render (View.page ~title:"Reports"
        [View.p [View.a (Option.get first.next) ~label:"Next"]]) in
    assert (List.mem "/reports?page=2&amp;per_page=2" (String.split_on_char '"' html));
    let simple = get (Links.simple ~base (db (P.simple_paginate session reports 7L (request 2 2)))) in
    assert (string simple.current = "/reports?page=2&per_page=2");
    assert (simple.previous = Some first.first && simple.next = None && simple.last = None);
    let outside = get (Links.counted ~base (counted 7L 7 2)) in
    check (Some "/reports?page=6&per_page=2") outside.previous;
    assert (outside.next = None && outside.last = first.last);
    let empty = get (Links.counted ~base (counted 99L 1 2)) in
    assert (empty.next = None && empty.previous = None && empty.last = Some empty.first);
    let capped = get (Links.counted ~base (counted 10L 10000 1)) in
    check (Some "/reports?page=9999&per_page=1") capped.previous;
    assert (capped.next = None && capped.last = None);
    let ambiguous = get (Url.of_string "/reports?page=17") in
    assert (Result.is_error (Links.counted ~base:ambiguous first_result));
    Ok ())))
