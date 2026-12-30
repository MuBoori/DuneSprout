open Framework_db
module T = Postgres.Tenant
module D = Schema.Tenant_v1
module Q = Query
module S = Sql_type

type t = { binding : T.binding; work : Postgres.Unit_of_work.t option }
type repository = t
type note = {id : int64; key : string; body : string}
let table = Q.table "demo_tenant_notes"
let n = S.int64
let k = S.text ~max_bytes:64 ()
let b = S.text ~max_bytes:1024 ()
let scalar = S.scalar
let id_col = Q.column table "id" n
let tenant = Q.column table "tenant_id" n
let key_col = Q.column table "note_key" k
let body_col = Q.column table "body" b
let layout = D.layout ~id:id_col ~tenant ~insert:[D.Field key_col;D.Field body_col] ~update:[D.Field body_col]
let bind ~pool ~login ~tenant_id =
  Result.map (fun binding -> { binding; work = None }) (T.bind ~pool ~login ~tenant_id layout)

let in_work repo work = { repo with work = Some work }
let run repo callback = match repo.work with
  | None -> T.run repo.binding callback
  | Some work -> Postgres.Work.with_tenant repo.binding work callback
let row = Q.pair (Q.field id_col) (Q.pair (Q.field key_col) (Q.field body_col))
let note (id,(key,body)) = {id;key;body}
let own () = Q.left (Q.param n)
let inside parameter = Q.right (scalar n) parameter
let by_tenant () = Q.equal tenant (own ())
let by_id value = Q.and_ (by_tenant ()) (Q.equal id_col (inside value))
let params rest = S.pair (scalar n) rest
let all = Q.select table ~params:(params S.unit) row ~where:(by_tenant ()) ~order_by:[Q.asc id_col] ~limit:50
let one = Q.find table ~params:(params (scalar n)) row ~where:(by_id (Q.param n))
let add = Q.insert table ~params:(params (S.pair (scalar k) (scalar b)))
  [Q.set tenant (own ()); Q.set key_col (inside (Q.left (Q.param k)));
   Q.set body_col (inside (Q.right (scalar k) (Q.param b)))] ~returning:row
let change = Q.update table ~params:(params (S.pair (scalar b) (scalar n)))
  [Q.set body_col (inside (Q.left (Q.param b)))] ~where:(by_id (Q.right (scalar b) (Q.param n)))
let delete = Q.delete table ~params:(params (scalar n)) ~where:(by_id (Q.param n))
let list repo = run repo (fun access -> Result.map (List.map note) (T.collect access all ()))
let find repo id = run repo (fun access -> Result.map (Option.map note) (T.find_opt access one id))
let create repo ~key ~body = run repo (fun access -> Result.map note (T.find access add (key,body)))
let update repo id ~body = run repo (fun access -> Result.map ((=) 1) (T.exec access change (body,id)))
let remove repo id = run repo (fun access -> Result.map ((=) 1) (T.exec access delete id))

module Standby = struct
  module P = Postgres.Tenant_standby
  type reader = P.reader
  type t = P.t
  type fence = P.fence
  type 'a confirmed = Fenced of 'a * fence | Committed_without_fence of 'a
  type read_error = Fence_lag | Fence_refused | Read_failed of Framework_db.Error.t

  let bind ~pool ~login ~login_oid ~tenant_id =
    P.bind ~pool ~login ~login_oid ~tenant_id layout

  let approve ~writer ~reader ~system_identifier ~timeline =
    match writer.work with
    | Some _ -> Error Framework_db.Error.Invalid_config
    | None -> P.approve ~writer:writer.binding ~reader ~system_identifier ~timeline

  let run_fenced pair f =
    Result.map (function
      | P.Fenced (value,fence) -> Fenced (value,fence)
      | P.Committed_without_fence value -> Committed_without_fence value)
      (P.run_fenced pair f)

  let descriptor =
    match P.lookup layout ~id:id_col ~tenant row with
    | Ok lookup -> lookup
    | Error _ -> invalid_arg "invalid tenant notes standby lookup"

  let find_after pair fence id =
    match P.find_opt_after pair fence descriptor id with
    | Ok row -> Ok (Option.map note row)
    | Error Postgres.Read_router.Fence_lag -> Error Fence_lag
    | Error Postgres.Read_router.Fence_refused -> Error Fence_refused
    | Error (Postgres.Read_router.Read_failed error) -> Error (Read_failed error)
end
