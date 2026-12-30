module J = Framework_core.Json_api

type projection = {id : string; title : string; summary : string; private_marker : string}
let item = {id="7"; title="Public \"title\""; summary="<reviewed summary>"; private_marker="private marker"}

module Projection = struct
  type t = projection
  let id row = row.id
  let field_preview_title row = row.title
  let field_summary row = row.summary
end

module Book = Book_preview_resource.Make (Projection)
module Identity = Identity_resource.Make (Projection)

let resource_route path name resource =
  let resource = Result.get_ok resource in
  let path = Result.get_ok (Framework_core.Safe_url.of_string path) in
  let endpoint = Result.get_ok (H.public_json_api_get ~name ~path ~resource
    ~reason:"Owned fixture exposes only the reviewed public projection") in
  H.route endpoint (fun () query -> H.json_api (Result.get_ok (J.query_one query item)))

let make ?assets ~bind extra =
  make ?assets ~bind (resource_route "/resource" "fixture.resource" Book.resource ::
    resource_route "/identity" "fixture.identity" Identity.resource :: extra)
