open Framework_db
module Http = Framework_http.Http
module View = Framework_view.View
module Url = Framework_core.Safe_url
module P = Postgres
module Q = Query
module J = Framework_core.Json_api

let db = function Ok value -> value | Error e -> failwith (Error.message e)
let get = function Ok value -> value | Error _ -> failwith "invalid fixture configuration"
let path = get (Url.of_string "/reports")
let resource_path = get (Url.of_string "/reports/resources")
let table = Q.table "wire_reports"
let id = Q.column table "id" Sql_type.int64
let title = Q.column table "title" (Sql_type.text ~max_bytes:64 ())
let published = Q.column table "public" Sql_type.bool
let layout row =
  Q.Pagination.select ~params:(Sql_type.scalar Sql_type.bool) row
    ~where:(Q.equal published (Q.param Sql_type.bool)) ~sort:id ~tie:(Q.Key.identity id) ~direction:Ascending

let reports =
  layout (Q.field title)
let report_resources = layout (Q.pair (Q.field id) (Q.field title))
let resource =
  let authors = get (J.resource ~type_:"authors" ~id:(fun id -> "author-" ^ Int64.to_string id) [
    J.attribute "name" (fun id -> J.String ("Author " ^ Int64.to_string id));
  ]) in
  get (J.resource ~type_:"reports" ~id:(fun (id, _) -> Int64.to_string id) [
    J.attribute "title" (fun (_, title) -> J.String title);
    J.include_to_one "author" authors (fun (id, _) -> J.Loaded id);
  ])

let render pool endpoint () (input : Http.page_input) =
  let request = db (Q.Pagination.request ~page:input.page ~per_page:input.per_page) in
  let page = db (P.use pool (fun session -> P.paginate session reports true request)) in
  let links = get (Pagination_links.counted_for endpoint page) in
  let navigation = List.filter_map (fun (url, label) ->
      Option.map (fun href -> View.a href ~label) url) [links.previous,"Previous"; links.next,"Next"] in
  Http.html (View.page ~title:"Published reports" [
    View.unordered_list ~item:(fun title -> [View.p [View.text title]]) page.page.items;
    View.p navigation])

let render_resource pool () request =
  let offset = db (Q.Pagination.request ~page:(J.Paged.page request) ~per_page:(J.Paged.per_page request)) in
  let page = db (P.use pool (fun session -> P.paginate session report_resources true offset)) in
  let links = get (Pagination_links.counted_json_api request page) in
  Http.json_api (get (J.query_collection ~links (J.Paged.selection request) page.page.items))

let () = Eio_main.run @@ fun env -> Eio.Switch.run @@ fun sw ->
  let cfg = db (P.Config.runtime ~uri:(Sys.getenv "FRAMEWORK_TEST_APP_URI") ()) in
  db (P.with_pool ~stdenv:(env :> Caqti_eio.stdenv) cfg (fun pool ->
    let endpoint = get (Http.public_paged_get ~name:"reports" ~path ~reason:"Published report titles"
        ~default_per_page:2) in
    let resources = get (Http.public_paged_json_api_get ~name:"report.resources" ~path:resource_path
      ~reason:"Published report resources" ~default_per_page:2 ~max_per_page:10 ~resource) in
    let routes = get (Http.create [Http.route endpoint (render pool endpoint);
      Http.route resources (render_resource pool)]) in
    get (Framework_http_bootstrap.run ~sw ~net:(Eio.Stdenv.net env) ~clock:(Eio.Stdenv.mono_clock env)
      ~port:0 ~on_listening:(fun port -> Printf.printf "LISTENING 127.0.0.1:%d\n%!" port) routes);
    Ok ()))
