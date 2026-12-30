open Cache_engine
module Db = Framework_db
module P = Db.Postgres
module U = P.Unit_of_work
module W = P.Work
module Q = Db.Query
module S = Db.Sql_type
module D = Db.Schema

let db = Cache_postgres.db
let maximum = 256
let max_batch = 16
let bigint = S.scalar S.int64
let address_type = S.text ~max_bytes:max_address ()
let addresses = S.scalar address_type

module Gate = struct
  let table = Q.table "fw_cache_outbox_gate"
  let key = Q.column table "gate" S.int64
  let cache_key = Q.column table "cache_gate" S.int64
  let pending = Q.column table "pending" S.int64
  let marker = Q.column table "producer_scope_v2" S.bool
  let lock = Q.lock_key (Q.Key.unique key) (Q.pair (Q.field pending) (Q.field marker))
  let version = Q.find table ~params:bigint (Q.field marker) ~where:(Q.equal key (Q.param S.int64))
end

module Jobs = struct
  let table = Q.table "fw_cache_invalidations"
  let id = Q.column table "id" S.int64
  let address = Q.column table "address" address_type
  let key = Q.Key.identity id
  let push = Q.insert_batch table ~params:addresses [Q.set address (Q.param address_type)]
  let total = Q.count table ~params:S.unit ~where:Q.all
  let first = Q.select table ~params:S.unit (Q.pair (Q.field id) (Q.field address))
    ~where:Q.all ~order_by:[Q.asc id] ~limit:max_batch
  let delete = Q.delete_batch key
end

let install =
  let check name predicate = D.Check.add (D.Check.make ~name predicate) in
  [
    D.create_table Gate.table [D.key_column (Q.Key.unique Gate.key);
      D.reference Gate.cache_key ~parent:(Q.Key.unique Cache_postgres.Gate.key);
      D.column "pending" S.int64];
    check "fw_cache_outbox_singleton" (D.Check.and_ (D.Check.value Gate.key Eq 1L)
      (D.Check.value Gate.cache_key Eq 1L));
    check "fw_cache_outbox_capacity" (D.Check.and_ (D.Check.value Gate.pending Ge 0L)
      (D.Check.value Gate.pending Le (Int64.of_int maximum)));
    D.seed_int64_row Gate.table [Gate.key,1L;Gate.cache_key,1L;Gate.pending,0L];
    D.create_table Jobs.table [D.key_column Jobs.key;D.column "address" address_type];
  ]

let isolate = D.Cache_outbox_v2.isolate
let enroll ~login namespace = D.Cache_outbox_v2.enroll ~login ~namespace
let revoke_producer = D.Cache_outbox_v2.revoke

type producer = {pool:P.pool;namespace:namespace}
type staging = {producer:producer;work:U.t;mutable keys:string list;mutable count:int}
type pending = staging option Atomic.t
type worker = {tagged:bool;worker_pool:P.pool; limits:limits}

let producer ~pool namespace = {pool;namespace}

let defer pending key =
  match Atomic.get pending with
  | None -> Error Unavailable
  | Some active ->
      let address = Key.address_in active.producer.namespace key in
      let result = W.guard ~pool:active.producer.pool active.work (fun () ->
        if List.mem address active.keys then Ok ()
        else if active.count >= max_batch then Error Db.Error.Busy
        else (
          active.keys <- address :: active.keys;
          active.count <- active.count + 1;
          Ok ())) in
      match result with Ok () -> Ok () | Error Db.Error.Busy -> Error Capacity | Error _ -> Error Unavailable

let capacity = Int64.of_int maximum
let lock access =
  let* pending = W.lock access Gate.lock 1L in
  match pending with
  | Some (count,true) when count >= 0L && count <= capacity -> Ok count
  | _ -> Error Db.Error.Invalid_config

let enqueue access targets count =
  let* version = W.find_opt access Gate.version 1L in
  if version <> Some true then Error Db.Error.Invalid_config else
  match W.insert_batch access Jobs.push targets with
  | Ok inserted when inserted = count -> Ok ()
  | Error Db.Error.Conflict -> Error Db.Error.Busy
  | Ok _ -> Error Db.Error.Invalid_data
  | Error _ as err -> err

let run producer f =
  U.run (P.unit_of_work producer.pool) (fun work ->
    let active = {producer;work;keys=[];count=0} in
    let pending = Atomic.make (Some active) in
    let* value = Fun.protect ~finally:(fun () -> Atomic.set pending None) (fun () -> f work pending) in
    let* () = match active.keys with
      | [] -> Ok ()
      | keys -> W.with_access ~pool:producer.pool work (fun access -> enqueue access (List.rev keys) active.count) in
    Ok value)

let actual_count access =
  let* entries = db (lock access) in
  let* count = db (W.find access Jobs.total ()) in
  if count <> entries then Error Corrupt else Ok entries

let pending worker =
  Cache_postgres.transaction ~pool:worker.worker_pool (fun access ->
    Result.map Int64.to_int (actual_count access))

let worker ?(tagged=false) ~pool limits =
  let worker = {tagged;worker_pool=pool;limits} in
  let* _ = pending worker in
  Ok worker

let decode address =
  match String.split_on_char ':' address with
  | [scope;("t"|"b"|"i" as tag);name] ->
      (match namespace scope,validated_name 96 name with
       | Ok scope,Ok name -> Ok (address,storage_address scope (String.uppercase_ascii tag) name)
       | _ -> Error Corrupt)
  | _ -> Error Corrupt

let rec validate = function
  | [] -> Ok []
  | (id,address) :: rest ->
      let* keys = decode address in
      let* tail = validate rest in
      Ok ((id,keys) :: tail)

let rec clear tx = function
  | [] -> Ok ()
  | (_, (address,fence)) :: rest ->
      let* _ = invalidate_addresses tx address fence in
      clear tx rest

let deliver worker ~limit =
  if limit < 1 || limit > max_batch then Error Invalid_input else
  Cache_postgres.transaction ~pool:worker.worker_pool (fun access ->
    let* total = actual_count access in
    if total = 0L then Ok 0 else
    let* batch = db (W.collect access Jobs.first ()) in
    let rows = List.take limit batch in
    let selected = List.length rows in
    if selected <> min limit (Int64.to_int total) then Error Corrupt else
    let* targets = validate rows in
    let* () = Cache_postgres.transition ~tagged:worker.tagged access ~expected_incarnation:None worker.limits (fun _ _ _ tx ->
      clear tx targets) in
    let* removed = db (W.delete_batch access Jobs.delete (List.map fst targets)) in
    if removed <> selected then Error Corrupt else
    let* remaining = actual_count access in
    if remaining <> Int64.sub total (Int64.of_int removed) then Error Corrupt
    else Ok removed)
