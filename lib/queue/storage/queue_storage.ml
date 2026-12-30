open Framework_db

module Columns = struct
  let operation_key = Sql_type.text ~max_bytes:32 ()
  let job_name = Sql_type.text ~max_bytes:64 ()
  let payload = Sql_type.text ~max_bytes:4096 ()
  module Gate = struct
    let table = Query.table "fw_job_gate"
    let gate_key = Query.column table "gate_key" Sql_type.int64
    let physical = Query.column table "physical" Sql_type.int64
    let floor_ms = Query.column table "floor_ms" Db_time.scalar
  end
  module Job = struct
    let table = Query.table "fw_jobs"
    let column name scalar = Query.column table name scalar
    let id = column "id" Sql_type.int64
    let op_key = column "op_key" operation_key
    let job_name = column "job_name" job_name
    let version = column "version" Sql_type.int64
    let payload = column "payload" payload
    let active = column "active" Sql_type.bool
    let state = column "state" Sql_type.int64
    let attempt = column "attempt" Sql_type.int64
    let reason = column "reason" Sql_type.int64
    let lock_slot = column "lock_slot" Sql_type.int64
    let floor_ms = column "floor_ms" Db_time.scalar
    let next_ms = column "next_ms" Db_time.scalar
  end
end

module Routing = struct
  module Q = Query
  module W = Postgres.Work
  module D = Queue_declaration
  module J = Columns.Job

  let scalar = Sql_type.text ~max_bytes:32 ()
  let queue = Q.column J.table "queue_name" scalar
  let default = D.Queue.to_string D.Queue.default

  let admitted name maximum =
    let open Schema.Check in
    make ~name
      (and_ (and_ (value J.version Ge 1L) (value J.version Le maximum))
         (or_ (value J.version Gt D.Storage.ordinary_max) (value queue Eq default)))

  let standalone = admitted "fw_jobs_route_identity_v1" D.Storage.routed_max

  let install =
    let open Schema.Check in
    let legacy = make ~name:"fw_jobs_route_legacy_versions"
        (and_ (value J.version Ge 1L) (value J.version Le D.Storage.ordinary_max)) in
    [add legacy; Schema.add_column J.table (Schema.Default.column queue default);
     add standalone; drop legacy;
     Schema.create_index ~name:"fw_jobs_route_due_v1" J.table
       ["queue_name";"job_name";"version";"active";"next_ms";"id"]]

  let chains = admitted "fw_jobs_route_identity_v2" D.Storage.routed_chain_max

  let chain_install =
    let open Schema.Check in
    let existing = admitted "fw_jobs_route_standalone_versions" D.Storage.routed_max in
    [add existing; add chains; drop standalone; drop existing]

  let batch_install =
    let open Schema.Check in
    let existing = admitted "fw_jobs_route_chain_versions" D.Storage.routed_chain_max in
    let expanded = admitted "fw_jobs_route_identity_v3" D.Storage.routed_batch_max in
    [add existing; add expanded; drop chains; drop existing]

  let select = Q.find J.table ~params:(Sql_type.scalar Sql_type.int64) (Q.field queue)
    ~where:(Q.equal J.id (Q.param Sql_type.int64))
  let for_job access id =
    match W.find_opt access select id with
    | Ok (Some value) -> Result.map_error (fun _ -> Error.Invalid_data) (D.Queue.make value)
    | Ok None -> Error Error.Invalid_data
    | Error _ as error -> error
end

module Trace = struct
  module Q = Query
  module W = Postgres.Work
  module Id = Framework_core.Trace_id

  let table = Q.table "fw_job_trace_v1"
  let trace_text = Sql_type.text ~max_bytes:32 ()
  let job_id = Q.column table "job_id" Sql_type.int64
  let trace_id = Q.column table "trace_id" trace_text
  let id_param = Q.param Sql_type.int64
  let id_type = Sql_type.scalar Sql_type.int64

  let install =
    let fk = Schema.Foreign_key.required ~name:"fw_job_trace_v1_job_fk" job_id
        ~parent:(Q.Key.identity Columns.Job.id)
      |> Schema.Foreign_key.with_actions ~on_delete:Cascade ~on_update:Restrict in
    [Schema.create_table table
       [Schema.column ~unique:true "job_id" Sql_type.int64; Schema.column "trace_id" trace_text];
     Schema.Foreign_key.add fk]

  let uninstall = Schema.drop_table table

  let insert = Q.insert table
      ~params:(Sql_type.pair id_type (Sql_type.scalar trace_text))
      [Q.set job_id (Q.left id_param); Q.set trace_id (Q.right id_type (Q.param trace_text))]
      ~returning:(Q.field job_id)

  let lookup = Q.find table ~params:id_type (Q.field trace_id) ~where:(Q.equal job_id id_param)

  let attach access ~job id =
    Result.map (fun _ -> ()) (W.find access insert (job, Id.to_string id))

  let find access ~job =
    Result.bind (W.find_opt access lookup job) (function
      | None -> Ok None
      | Some text ->
          match Id.Adapter.of_storage text with
          | Some id -> Ok (Some id)
          | None -> Error Error.Invalid_data)
end

module Unique = struct
  module Q = Query
  module W = Postgres.Work
  module Scope = Queue_declaration.Uniqueness_scope
  let ( let* ) = Result.bind
  let table = Q.table "fw_job_uniqueness_v1"
  let number = Sql_type.int64
  let name_type = Columns.job_name
  let scope_type = Sql_type.text ~max_bytes:64 ()
  let job_id = Q.column table "job_id" number
  let name = Q.column table "job_name" name_type
  let version = Q.column table "version" number
  let scope = Q.column table "scope" scope_type
  let typ = Sql_type.scalar
  let pair = Sql_type.pair
  let one = typ number
  let tail = pair (typ number) (typ scope_type)
  let identity = pair (typ name_type) tail
  let fields = Q.pair (Q.field name) (Q.pair (Q.field version) (Q.field scope))
  let tail_param p = Q.right (typ name_type) p
  let matches =
    Q.and_ (Q.equal name (Q.left (Q.param name_type)))
      (Q.and_ (Q.equal version (tail_param (Q.left (Q.param number))))
         (Q.equal scope (tail_param (Q.right one (Q.param scope_type)))))

  let install =
    let unique = Schema.Unique.make ~name:"fw_job_uniqueness_v1_scope"
      name [Schema.Unique.Field version; Schema.Unique.Field scope] in
    let module F = Schema.Foreign_key in
    let fk = F.required ~name:"fw_job_uniqueness_v1_job_fk" job_id
      ~parent:(Q.Key.identity Columns.Job.id)
      |> F.with_actions ~on_delete:Restrict ~on_update:Restrict in
    [Schema.create_table table [
        Schema.column ~unique:true "job_id" number; Schema.column "job_name" name_type;
        Schema.column "version" number; Schema.column "scope" scope_type];
     Schema.Unique.add unique; F.add fk]

  type held = { id:int64; name:string; version:int64; scope:Scope.t }

  let lookup = Q.find table ~params:identity (Q.field job_id) ~where:matches
  let by_job = Q.find table ~params:one fields ~where:(Q.equal job_id (Q.param number))
  let data ~name ~version scope = name,(version,Scope.to_string scope)
  let owner access ~name ~version scope =
    let* found = W.find_opt access lookup (data ~name ~version scope) in
    match found with Some id when id <= 0L -> Error Error.Invalid_data | _ -> Ok found

  let insert =
    let body p = Q.right one p in
    let tail p = body (tail_param p) in
    Q.insert table ~params:(pair one identity) [
      Q.set job_id (Q.left (Q.param number));
      Q.set name (body (Q.left (Q.param name_type)));
      Q.set version (tail (Q.left (Q.param number)));
      Q.set scope (tail (Q.right one (Q.param scope_type)));
    ] ~returning:(Q.pair (Q.field job_id) fields)

  let attach access ~job ~name ~version scope =
    let expected = job,data ~name ~version scope in
    let* stored = W.find access insert expected in
    if stored = expected then Ok () else Error Error.Invalid_data

  let hold access ~job ~name ~version ~expected_scope =
    let* value = W.find_opt access by_job job in
    match value with
    | Some (stored_name, (stored_version, label)) when name = stored_name && version = stored_version ->
        let* scope = Result.map_error (fun _ -> Error.Invalid_data) (Scope.make label) in
        if Option.fold ~none:true ~some:((=) scope) expected_scope
        then Ok {id=job;name;version;scope} else Error Error.Invalid_data
    | _ -> Error Error.Invalid_data

  let release_row =
    let body p = Q.right one p in
    let trailing p = body (tail_param p) in
    Q.delete table ~params:(pair one identity)
      ~where:(Q.and_ (Q.equal job_id (Q.left (Q.param number)))
        (Q.and_ (Q.equal name (body (Q.left (Q.param name_type))))
          (Q.and_ (Q.equal version (trailing (Q.left (Q.param number))))
            (Q.equal scope (trailing (Q.right one (Q.param scope_type)))))))

  let release access (held : held) =
    let* count = W.exec access release_row (held.id, data ~name:held.name ~version:held.version held.scope) in
    if count = 1 then Ok () else Error Error.Invalid_data
end

module Chain = struct
  module Q = Query
  module S = Sql_type
  module W = Postgres.Work
  let ( let* ) = Result.bind
  let table = Q.table "fw_job_chain_members_v1"
  let job_id = Q.column table "job_id" S.int64
  let length = Q.column table "step_count" S.int64
  let identity_type = S.text ~max_bytes:1024 ()
  let plan_identity = Q.column table "plan_identity" identity_type
  type member = {length:int; plan_identity:string}
  type layout = {member:member; on_success:bool; on_failure:bool}
  let maximum = Int64.of_int Queue_declaration.Chain_key.max_steps
  let valid_length value = value >= 2L && value <= maximum
  let stride = 16L
  let callback_flags ~on_success ~on_failure =
    (if on_success then 1 else 0) + (if on_failure then 2 else 0)
  let stored_length ~length ~on_success ~on_failure =
    Int64.add (Int64.of_int length)
      (Int64.mul stride (Int64.of_int (callback_flags ~on_success ~on_failure)))

  let length_range flags =
    let offset = Int64.mul stride (Int64.of_int flags) in
    Schema.Check.(and_ (value length Ge (Int64.add offset 2L))
                       (value length Le (Int64.add offset maximum)))

  let legacy_length = Schema.Check.make ~name:"fw_job_chain_members_v1_length" (length_range 0)

  let callbacks_install =
    (* Callback rows and their steps exceed the historical length range.
       Older workers therefore refuse them before changing a job row. *)
    let expanded = Schema.Check.(make ~name:"fw_job_chain_members_v2_layout"
      (or_ (or_ (length_range 0) (length_range 1))
           (or_ (length_range 2) (length_range 3)))) in
    Schema.Check.[drop legacy_length; add expanded]

  let install =
    let module F = Schema.Foreign_key in
    let fk = F.required ~name:"fw_job_chain_members_v1_job_fk" job_id
      ~parent:(Q.Key.identity Columns.Job.id)
      |> F.with_actions ~on_delete:Cascade ~on_update:Restrict in
    let checked = Schema.Check.add legacy_length in
    [Schema.create_table table [Schema.column ~unique:true "job_id" S.int64;
                                Schema.column "step_count" S.int64;
                                Schema.column "plan_identity" identity_type];
     F.add fk; checked]

  let number = S.scalar S.int64
  let tail = S.pair number (S.scalar identity_type)
  let projection = Q.pair (Q.field length) (Q.field plan_identity)
  let add = Q.insert table ~params:(S.pair number tail)
    [Q.set job_id (Q.left (Q.param S.int64));
     Q.set length (Q.right number (Q.left (Q.param S.int64)));
     Q.set plan_identity (Q.right number (Q.right number (Q.param identity_type)))]
    ~returning:(Q.pair (Q.field job_id) projection)
  let lookup = Q.find table ~params:number projection
    ~where:(Q.equal job_id (Q.param S.int64))

  let attach_with_callbacks access ~job ~length ~plan_identity ~on_success ~on_failure =
    let stored = stored_length ~length ~on_success ~on_failure in
    if job <= 0L || not (valid_length (Int64.of_int length)) || plan_identity = ""
    then Error Error.Invalid_data else
    let expected = (job,(stored,plan_identity)) in
    let* found = W.find access add expected in
    if found = expected then Ok () else Error Error.Invalid_data

  let attach access ~job ~length ~plan_identity =
    attach_with_callbacks access ~job ~length ~plan_identity ~on_success:false ~on_failure:false

  let routed_prefix = "rq1:"

  let valid_digest value =
    String.length value = 64 && String.for_all
      (function '0' .. '9' | 'a' .. 'f' -> true | _ -> false) value

  let attach_routed access ~job ~length ~plan_digest ~destination ~on_success ~on_failure =
    if not (valid_digest plan_digest) then Error Error.Invalid_data else
    let plan_identity = routed_prefix ^ plan_digest ^ ":" ^ Queue_declaration.Queue.to_string destination in
    attach_with_callbacks access ~job ~length ~plan_identity ~on_success ~on_failure

  let read_layout access ~job =
    let* found = W.find_opt access lookup job in
    match found with
    | Some (count, plan_identity) when count >= 0L && count < Int64.mul 4L stride && plan_identity <> "" ->
        let flags = Int64.to_int (Int64.div count stride) in
        let length = Int64.rem count stride in
        if not (valid_length length) then Error Error.Invalid_data else
        Ok {member={length=Int64.to_int length;plan_identity};
            on_success=flags land 1 <> 0;on_failure=flags land 2 <> 0}
    | _ -> Error Error.Invalid_data

  let find_layout access ~job =
    let* layout = read_layout access ~job in
    if String.starts_with ~prefix:routed_prefix layout.member.plan_identity
    then Error Error.Invalid_data else Ok layout

  let find_routed_layout access ~job =
    let* layout = read_layout access ~job in
    match String.split_on_char ':' layout.member.plan_identity with
    | ["rq1"; plan_identity; route] when valid_digest plan_identity ->
        let* destination = Queue_declaration.Queue.make route
          |> Result.map_error (fun _ -> Error.Invalid_data) in
        Ok ({layout with member={layout.member with plan_identity}},destination)
    | _ -> Error Error.Invalid_data

  let find access ~job =
    let* layout = find_layout access ~job in
    if layout.on_success || layout.on_failure then Error Error.Invalid_data
    else Ok layout.member
end

module Job_batch = Queue_batch_storage
