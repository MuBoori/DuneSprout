open Framework_db
module Q = Query
module T = Schema.Tenant_v1
module R = Postgres.Read_router

let table = Q.table "fw_route_tenant_marker"
let id = Q.column table "id" Sql_type.int64
let tenant = Q.column table "tenant_id" Sql_type.int64
let label_type = Sql_type.text ~max_bytes:32 ()
let label = Q.column table "label" label_type
let owned_private = Q.column table "private_value" label_type
let layout = T.layout ~id ~tenant ~insert:[T.Field label; T.Field owned_private] ~update:[]

let print_schema () =
  let actions = T.authority @ [
    Schema.create_table table [
      Schema.column ~unique:true "id" Sql_type.int64;
      T.tenant_reference tenant;
      Schema.column "label" label_type;
      Schema.column "private_value" label_type;
    ];
  ] @ T.protect layout in
  List.iter (fun action -> print_endline (Schema.sql action ^ ";")) actions

let row = Q.pair (Q.field id) (Q.pair (Q.field tenant) (Q.field label))
let visible = Q.Read.select table ~params:Sql_type.unit row ~where:Q.all ~order_by:[Q.asc id] ~limit:8
let tenant_rows = Q.Read.select table ~params:(Sql_type.scalar Sql_type.int64) row
    ~where:(Q.equal tenant (Q.param Sql_type.int64)) ~order_by:[Q.asc id] ~limit:8
let private_value = Q.Read.find table ~params:(Sql_type.scalar Sql_type.int64)
    (Q.field owned_private) ~where:(Q.equal id (Q.param Sql_type.int64))
let bindings =
  let table = Q.table "fw_tenant_bindings" in
  let column = Q.column table "tenant_id" Sql_type.int64 in
  Q.Read.select table ~params:Sql_type.unit (Q.field column) ~where:Q.all
    ~order_by:[Q.asc column] ~limit:4

let baseline = [1L, (1L, "initial")]
let current = baseline @ [3L, (1L, "later")]

let observe ?consistency router expected =
  let open Router_checks in
  let rows query parameters = R.collect ?consistency router query parameters in
  check "tenant rows" (Ok expected) (rows visible ());
  check "foreign tenant predicate" (Ok []) (rows tenant_rows 2L);
  check "role binding visibility" (Ok (if expected = [] then [] else [1L])) (rows bindings ());
  check "private projection refused" (Error Error.Database)
    (R.find_opt ?consistency router private_value 1L);
  check "tenant rows after denied projection" (Ok expected) (rows visible ())

let run mode router =
  let primary, standby = match mode with
    | "tenant_paused" -> current, baseline
    | "tenant_caught_up" -> current, current
    | "tenant_revocation_paused" -> [], current
    | "tenant_revoked" -> [], []
    | _ -> failwith "unknown tenant fixture" in
  Router_checks.identities router;
  observe ~consistency:Fresh router primary;
  observe ~consistency:May_lag router standby;
  if mode = "tenant_revocation_paused" then observe router primary
