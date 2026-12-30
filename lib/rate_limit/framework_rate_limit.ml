open Framework_db
open Framework_http_internal
module H = Framework_http.Http
module Pg = Postgres
module Q = Query
module S = Sql_type
module W = Pg.Work
let ( let* ) = Result.bind

type policy = Declaration.rate_limit
let declaration_error = function
  | Declaration.Invalid_declaration -> H.Invalid_declaration
  | Duplicate_declaration -> Duplicate_declaration
  | Too_many_routes -> Too_many_routes
let policy ~name ~limit ~window_seconds =
  Result.map_error declaration_error (Declaration.rate_limit ~name ~limit ~window_seconds)
let account_policy ~name ~limit ~window_seconds =
  Result.map_error declaration_error (Declaration.account_rate_limit ~name ~limit ~window_seconds)
let max_capacity = 1000
let capacity_allowed capacity = capacity >= 1 && capacity <= max_capacity
let sweep_limit = 16
let invalid = Error Error.Invalid_data
let one = function 1 -> Ok () | _ -> invalid

let number = S.int64
let time = Db_time.scalar
let name_type = S.text ~max_bytes:48 ()
let scalar = S.scalar
let pair = S.pair
let fields a b = Q.pair (Q.field a) (Q.field b)

type admission = Admitted | Exhausted of int

module Engine (Subject : sig
  type t
  val prefix : string
  val login : string
  val column : string
  val scalar : t S.scalar
  val key_kind : Declaration.rate_key
  val check : t Q.column -> Schema.action list
  val valid : t -> bool
end) = struct
  module Gate = struct
    let table = Q.table (Subject.prefix ^ "_gate")
    let id = Q.column table "id" number
    let key = Q.Key.unique id
    let capacity = Q.column table "capacity" number
    let floor = Q.column table "floor_ms" time
    let projection = fields capacity floor
    let read = Q.find table ~params:(scalar number) projection ~where:(Q.equal id (Q.param number))
    let lock = Q.lock_key key projection
    let update = Q.update table ~params:(pair (scalar time) (scalar number))
      [Q.set floor (Q.left (Q.param time))]
      ~where:(Q.equal id (Q.right (scalar time) (Q.param number)))
  end

  module Policy = struct
    let table = Q.table (Subject.prefix ^ "_policies")
    let id = Q.column table "slot" number
    let name = Q.column table "policy" name_type
    let width = Q.column table "window_seconds" number
    let limit = Q.column table "quota" number
    let name_constraint = Schema.Unique.make ~name:(Subject.prefix ^ "_policy_name") name []
    let read = Q.find table ~params:(scalar name_type) (fields width limit)
      ~where:(Q.equal name (Q.param name_type))

    let seed index (policy : policy) =
      [Schema.Default.set name policy.policy;
       Schema.seed_int64_row table [id,Int64.of_int (index + 1);
         width,Int64.of_int policy.window_seconds; limit,Int64.of_int policy.limit];
       Schema.Default.drop name]
  end

  module Bucket = struct
    let table = Q.table (Subject.prefix ^ "_buckets")
    let slot = Q.column table "slot" number
    let policy = Q.column table "policy" name_type
    let subject = Q.column table Subject.column Subject.scalar
    let attempts = Q.column table "attempts" number
    let expires = Q.column table "expires_ms" time
    let slots = Q.select table ~params:S.unit (Q.field slot) ~where:Q.all
      ~order_by:[Q.asc slot] ~limit:max_capacity

    let due = Q.select table ~params:(scalar time) (fields slot expires)
      ~where:(Q.at_or_before expires (Q.param time)) ~order_by:[Q.asc expires; Q.asc slot] ~limit:sweep_limit
    let remove = Q.delete table ~params:(pair (scalar number) (scalar time))
      ~where:(Q.and_ (Q.equal slot (Q.left (Q.param number)))
        (Q.equal expires (Q.right (scalar number) (Q.param time))))

    let key_type = pair (scalar name_type) (scalar Subject.scalar)
    let state_type = pair (scalar number) (scalar time)
    let projection_type = pair (scalar number) state_type
    let identity_type = pair (scalar number) key_type
    let by_key = Q.and_ (Q.equal policy (Q.left (Q.param name_type)))
      (Q.equal subject (Q.right (scalar name_type) (Q.param Subject.scalar)))
    let projection = Q.pair (Q.field slot) (fields attempts expires)
    let read = Q.find table ~params:key_type projection ~where:by_key

    let insert =
      let identity parameter = Q.left parameter in
      let key parameter = identity (Q.right (scalar number) parameter) in
      let state parameter = Q.right identity_type parameter in
      Q.insert table ~params:(pair identity_type state_type) [
        Q.set slot (identity (Q.left (Q.param number)));
        Q.set policy (key (Q.left (Q.param name_type)));
        Q.set subject (key (Q.right (scalar name_type) (Q.param Subject.scalar)));
        Q.set attempts (state (Q.left (Q.param number)));
        Q.set expires (state (Q.right (scalar number) (Q.param time)))]
        ~returning:projection

    let update =
      let values parameter = Q.right projection_type parameter in
      Q.update table ~params:(pair projection_type state_type)
        [Q.set attempts (values (Q.left (Q.param number)));
         Q.set expires (values (Q.right (scalar number) (Q.param time)))]
        ~where:(Q.and_ (Q.equal slot (Q.left (Q.left (Q.param number))))
          (Q.and_ (Q.equal attempts (Q.left (Q.right (scalar number) (Q.left (Q.param number)))))
            (Q.equal expires (Q.left (Q.right (scalar number) (Q.right (scalar number) (Q.param time)))))))
  end

  let schema ~capacity ~policies =
    let module C = Schema.Check in
    let bounded name field minimum maximum =
      C.add (C.make ~name (C.and_ (C.value field C.Ge minimum) (C.value field C.Le maximum))) in
    if not (capacity_allowed capacity) || policies = [] || List.compare_length_with policies 32 > 0 ||
       List.exists (fun (p : policy) -> p.key <> Subject.key_kind) policies then
      Error Error.Invalid_config else
    let names = List.map (fun (p : policy) -> p.policy) policies in
    if List.length (List.sort_uniq String.compare names) <> List.length names then Error Error.Invalid_config else
    let seed_policy = List.concat (List.mapi Policy.seed policies) in
    let reference = Schema.Foreign_key.composite ~name:(Subject.prefix ^ "_bucket_policy") ~parent:Policy.name_constraint
      (Schema.Foreign_key.pair Bucket.policy ~parent:Policy.name) [] in
    let up = [
      Schema.create_table Gate.table [Schema.key_column Gate.key; Schema.column "capacity" number;
        Schema.time_column ~initial:`Epoch Gate.floor];
      C.add (C.make ~name:(Subject.prefix ^ "_single_gate") (C.value Gate.id C.Eq 1L));
      bounded (Subject.prefix ^ "_capacity") Gate.capacity 1L (Int64.of_int max_capacity);
      Schema.seed_int64_row Gate.table [Gate.id,1L; Gate.capacity,Int64.of_int capacity];
      Schema.create_table Policy.table [Schema.key_column (Q.Key.unique Policy.id); Schema.column "policy" name_type;
        Schema.column "window_seconds" number; Schema.column "quota" number];
      bounded (Subject.prefix ^ "_policy_slots") Policy.id 1L 32L;
      Schema.Unique.add Policy.name_constraint;
      bounded (Subject.prefix ^ "_policy_window") Policy.width 1L 3600L;
      bounded (Subject.prefix ^ "_policy_quota") Policy.limit 1L 1_000_000L;
    ] @ seed_policy @ [
      Schema.create_table Bucket.table [Schema.key_column (Q.Key.unique Bucket.slot); Schema.column "policy" name_type;
        Schema.column Subject.column Subject.scalar; Schema.column "attempts" number; Schema.time_column Bucket.expires];
    ] @ Subject.check Bucket.subject @ [
      bounded (Subject.prefix ^ "_bucket_slots") Bucket.slot 1L (Int64.of_int capacity);
      bounded (Subject.prefix ^ "_bucket_attempts") Bucket.attempts 1L 1_000_000L;
      Schema.Unique.add (Schema.Unique.make ~name:(Subject.prefix ^ "_bucket_key") Bucket.policy [Field Bucket.subject]);
      Schema.Foreign_key.add reference;
      Schema.create_index ~name:(Subject.prefix ^ "_due") Bucket.table ["expires_ms";"slot"];
    ] in
    Ok (up, [Schema.drop_table Bucket.table; Schema.drop_table Policy.table; Schema.drop_table Gate.table])

  type store = {pool : Pg.pool; capacity : int64}

  let with_postgres ~stdenv ~uri ~capacity run =
    if not (capacity_allowed capacity) then Error Error.Invalid_config else
    let* config = Pg.Config.local_runtime ~user:Subject.login ~uri () in
    Pg.with_pool ~stdenv config (fun pool ->
      let capacity = Int64.of_int capacity in
      let* row = Pg.use pool (fun session -> Pg.find_opt session Gate.read 1L) in
      match row with
      | Some (expected,_) when expected = capacity -> run {pool;capacity}
      | _ -> Error Error.Invalid_config)

  let now access floor =
    let* observed = W.wall_now access in
    if Db_time.compare observed floor < 0 then invalid else Ok observed

  let window_end ~width sample =
    let timestamp = Db_time.to_epoch_ms sample in
    let millis = Int64.mul 1000L width in
    let* opened = Db_time.of_epoch_ms (Int64.sub timestamp (Int64.rem timestamp millis)) in
    let* span = Db_time.span_ms millis in
    Db_time.add opened span

  let rec sweep access = function
    | [] -> Ok ()
    | expired :: rest ->
        let* count = W.exec access Bucket.remove expired in
        let* () = one count in
        sweep access rest

  let free_slot capacity slots =
    let rec first candidate = function
      | _ when candidate > capacity -> Error Error.Busy
      | slot :: rest when slot = candidate -> first (Int64.succ candidate) rest
      | slot :: _ when slot < candidate || slot > capacity -> invalid
      | _ -> Ok candidate in
    first 1L slots

  let reserve store (policy : policy) subject =
    if policy.key <> Subject.key_kind || not (Subject.valid subject) then Error Error.Invalid_config else
    Pg.Unit_of_work.run (Pg.unit_of_work store.pool) (fun context ->
      W.with_access ~pool:store.pool context (fun access ->
        let* gate = W.lock access Gate.lock 1L in
        let* floor = match gate with
          | Some (capacity, floor) when capacity = store.capacity -> Ok floor
          | _ -> Error Error.Invalid_config in
        let* configured = W.find_opt access Policy.read policy.policy in
        let width,limit = Int64.of_int policy.window_seconds,Int64.of_int policy.limit in
        if configured <> Some (width,limit) then Error Error.Invalid_config else
        let* cutoff = now access floor in
        let* due = W.collect access Bucket.due cutoff in
        let* () = sweep access due in
        let* current = now access cutoff in
        let* ends = window_end ~width current in
        let* bucket = W.find_opt access Bucket.read (policy.policy,subject) in
        let* exhausted = match bucket with
          | None ->
              let* slots = W.collect access Bucket.slots () in
              let* slot = free_slot store.capacity slots in
              let* inserted = W.find access Bucket.insert ((slot,(policy.policy,subject)),(1L,ends)) in
              if inserted = (slot,(1L,ends)) then Ok false else invalid
          | Some ((slot,(attempts,expires)) as observed) ->
              if slot < 1L || slot > store.capacity || attempts < 1L || attempts > limit then invalid
              else if Db_time.compare expires current > 0 && expires <> ends then invalid
              else if expires = ends && attempts = limit then Ok true
              else
                let attempts = if expires = ends then Int64.succ attempts else 1L in
                let* count = W.exec access Bucket.update (observed,(attempts,ends)) in
                let* () = one count in Ok false in
        let* confirmed_at = now access current in
        let* confirmed_window = window_end ~width confirmed_at in
        if confirmed_window <> ends then Error Error.Rollback_only else
        let* saved = W.exec access Gate.update (confirmed_at,1L) in
        let* () = one saved in
        if exhausted then
          let millis = Int64.sub (Db_time.to_epoch_ms ends) (Db_time.to_epoch_ms confirmed_at) in
          Ok (Exhausted (Int64.to_int (Int64.div (Int64.add millis 999L) 1000L)))
        else Ok Admitted))

end

module Peer = Engine (struct
  type t = string
  let prefix = "fw_public_limit"
  let login = "framework_public_limiter"
  let column = "peer"
  let scalar = S.text ~max_bytes:8 ()
  let key_kind = Declaration.Direct_ipv4
  let check _ = []
  let valid peer = String.length peer = 8
end)

let terminal_admission = function
  | Ok Admitted -> Ok ()
  | Ok (Exhausted seconds) ->
      (match Reply.retry_after seconds with
       | Some retry -> Error (Reply.Rate_limited retry)
       | None -> Error Reply.Unavailable)
  | Error _ -> Error Reply.Unavailable

module Account = struct
  include Engine (struct
    type t = int64
    let prefix = "fw_account_limit"
    let login = "framework_account_limiter"
    let column = "account_id"
    let scalar = S.int64
    let key_kind = Declaration.Verified_account
    let check id =
      [Schema.Check.add (Schema.Check.make ~name:"fw_account_limit_identity" (Schema.Check.value id Schema.Check.Gt 0L))]
    let valid id = id > 0L
  end)
  let policy = account_policy

  let admit store policy ~account_authority ~account_id =
    match store with
    | Some store when Pg.matches_database_authority store.pool account_authority ->
        terminal_admission (reserve store policy account_id)
    | _ -> Error Reply.Unavailable
end

module Tenant = struct
  include Engine (struct
    type t = string
    let prefix = "fw_tenant_limit"
    let login = "framework_tenant_limiter"
    let column = "tenant_key"
    let scalar = S.text ~max_bytes:56 ()
    let key_kind = Declaration.Verified_tenant
    let check _ = []
    let valid key = String.length key >= 38 && String.length key <= 56
  end)

  let policy ~name ~limit ~window_seconds =
    Result.map_error declaration_error (Declaration.tenant_rate_limit ~name ~limit ~window_seconds)

  let admit store policy identity =
    match store with
    | None -> Error Reply.Unavailable
    | Some store -> terminal_admission (Pg.Shared_tenant.with_quota_key identity (reserve store policy))
end

type store = Peer.store
let schema = Peer.schema
let with_postgres = Peer.with_postgres

let peer ingress =
  match Ingress.connected_peer ingress with
  | Some (`Tcp (ip,_)) ->
      let bytes = (ip :> string) in
      if String.length bytes <> 4 then None else
      let hex = "0123456789abcdef" in
      Some (String.init 8 (fun i ->
        let byte = Char.code bytes.[i / 2] in
        hex.[if i mod 2 = 0 then byte lsr 4 else byte land 15]))
  | _ -> None

let public_get ~store ~policy ~name ~path ~reason =
  Declaration.public_rate_limited_get ~policy ~name ~path ~reason
  |> Result.map_error declaration_error
  |> Result.map (fun declaration -> Contract.bind declaration ~prepare:(fun scope ingress ->
    match store,peer ingress with
    | Some store,Some peer ->
        let result = Peer.reserve store policy peer in
        Scope.check_handling scope;
        (match result with
         | Ok Admitted -> Ok ((),())
         | Ok (Exhausted seconds) ->
             (match Reply.retry_after seconds with
              | Some retry -> Error (Contract.Rate_limited retry)
              | None -> Error Contract.Unavailable)
         | Error _ -> Error Contract.Unavailable)
    | _ -> Error Contract.Unavailable))
