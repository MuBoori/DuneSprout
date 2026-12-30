open Framework_db
open Framework_http_internal
module H = Framework_http.Http
module D = Declaration
module A = Account_service
module Members = A.Shared_tenant
module Repo = Postgres.Shared_tenant
module Columns = Schema.Tenant_v1
module Rows = Query
module B = Reply.Browser_output
let ( let* ) = Result.bind

let table = Rows.table "demo_shared_tenant_notes"
let tenant = Rows.column table "tenant_id" Sql_type.int64
let id = Rows.column table "id" Sql_type.int64
let body_type = Sql_type.text ~max_bytes:160 ()
let body = Rows.column table "body" body_type
let layout = Columns.layout ~id ~tenant ~insert:[] ~update:[]
let actions =
  [Schema.create_table table [Schema.key_column (Rows.Key.identity id);
    Columns.tenant_reference tenant; Schema.column "body" body_type]] @ Schema.Shared_tenant_v1.protect layout

let grants = Schema.Shared_tenant_v1.read_grants layout [Columns.Field body]

type live = {pool : Postgres.pool; binding : Members.binding}
let bind ~data ~issuer =
  Result.map (fun binding -> {pool=data;binding}) (Members.bind ~data ~issuer layout)

let first = Rows.Read.select table ~params:(Sql_type.pair (Sql_type.scalar Sql_type.int64) Sql_type.unit)
  (Rows.field body) ~where:(Rows.equal tenant (Rows.left (Rows.param Sql_type.int64)))
  ~order_by:[Rows.asc id] ~limit:1

let plain_read grant binding ~tenant run =
  Result.map_error (function Error.Not_found -> Reply.Denied | _ -> Reply.Unavailable)
    (Members.read grant binding ~tenant run)

let checked result = Result.map_error (fun _ -> H.Invalid_declaration) result

let build admission ~live ~with_frame ~current =
  let* prefix = checked (Framework_core.Safe_url.of_string "/account/tenant-notes") in
  let* page = Option.to_result ~none:H.Invalid_declaration
      (B.layout ~title:"Shared tenant notes" ~introduction:"The first note in this tenant") in
  let declare, read = match admission with
    | None -> D.protected_numeric_get, plain_read
    | Some admission -> Members.limited_numeric_read admission, Members.read_with_admission admission in
  let* declaration = checked (declare ~name:"tenant.notes.first" ~prefix
      ~parameter:"tenant" ~policy:"accounts.tenant_member") in
  let prepare scope input numeric =
    let stage attempt =
      match live,current () with
      | Some live,Some service ->
          let* request = A.Input.recipient_read scope attempt input in
          A.Recipient.with_reader ~pool:live.pool service scope attempt request (fun grant ->
            let* notes = read grant live.binding ~tenant:(D.Numeric_id.to_int64 numeric)
              (fun access -> Repo.collect access first ()) in
            let text = match notes with [] -> "No shared note." | note::_ -> note in
            let* value = Option.to_result ~none:Reply.Unavailable (B.projection text) in
            Ok (Reply.unchanged_cookies attempt (fun () -> Ok (B.private_read (B.private_detail page value)))))
      | _ -> Error Reply.Unavailable in
    Result.map_error (fun _ -> Contract.Forbidden) (Reply.stage_browser scope stage) in
  let endpoint = Contract.bind_protected_numeric_browser declaration ~with_frame ~prepare in
  Ok [Contract.route_numeric endpoint (fun response _ -> response)]

let routes = build None
let routes_with_read_admission admission = build (Some admission)
