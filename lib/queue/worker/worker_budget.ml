open Framework_db
module B = Queue_bootstrap
module D = Queue_declaration
module Q = Query
module W = Postgres.Work
module S = Sql_type

let ( let* ) = Result.bind
let login = "framework_budget_worker"
let key (B.Declare job) = D.name job, D.version job
let unique values = List.length (List.sort_uniq compare values) = List.length values

type group = { slot:int; name:string; max_leases:int; jobs:B.declaration list }
type pin = (int64 * int64) * (int64 * (int64 * int64))
type t = { groups:group list; pin:pin }

let group ~slot ~name ~max_leases jobs =
  if slot < 1 || slot > 32 || not (D.valid_identity ~name ~version:1) ||
     max_leases < 1 || max_leases > 32 || jobs = [] || List.compare_length_with jobs 8 > 0 ||
     not (unique (List.map key jobs))
  then Error B.Invalid_declaration
  else Ok {slot; name; max_leases; jobs=List.sort (fun a b -> compare (key a) (key b)) jobs}

let cohort (B.Declare job) = match D.routing job with
  | None -> "ordinary"
  | Some _ when D.batch_job job -> "routed_batch"
  | Some _ when D.chain_job job -> "routed_chain"
  | Some _ -> "routed"

let inspect_groups groups =
  let contains value = List.exists (fun group -> List.exists (fun job -> cohort job = value) group.jobs) groups in
  let version =
    if contains "routed_batch" then 4 else if contains "routed_chain" then 3
    else if contains "routed" then 2 else 1 in
  `Assoc ["schema_version", `Int version; "kind", `String "postgresql_job_lease_budget";
          "groups", `List (List.map (fun group ->
            `Assoc ["slot", `Int group.slot; "name", `String group.name;
                    "max_leases", `Int group.max_leases;
                    "jobs", `List (List.map (fun declaration ->
                      let name, job_version = key declaration in
                      let fields = ["name", `String name; "version", `Int job_version] in
                      let cohort = cohort declaration in
                      `Assoc (if version = 1 then fields else fields @ ["cohort",`String cohort])) group.jobs)]) groups)]

let catalog groups =
  if groups = [] || List.compare_length_with groups 32 > 0 then Error B.Invalid_declaration
  else
  let jobs = List.concat_map (fun g -> List.map key g.jobs) groups in
  if List.compare_length_with jobs 64 > 0 ||
     not (unique (List.map (fun g -> g.slot) groups)) ||
     not (unique (List.map (fun g -> g.name) groups)) || not (unique jobs)
  then Error B.Invalid_declaration
  else
    let groups = List.sort (fun a b -> Int.compare a.slot b.slot) groups in
    let material = Yojson.Basic.to_string (inspect_groups groups) in
    let digest = Digestif.SHA256.(to_hex (digest_string material)) in
    let part offset length = Int64.of_string ("0x" ^ String.sub digest offset length) in
    Ok {groups; pin=((part 0 15,part 15 15),(part 30 15,(part 45 15,part 60 4)))}

let inspect catalog = inspect_groups catalog.groups

let matches catalog registry =
  List.for_all (fun group -> List.for_all (fun (B.Declare job) -> B.contains registry job) group.jobs)
    catalog.groups

let group_for catalog descriptor =
  List.find_opt (fun group -> List.exists (fun job -> key job = descriptor) group.jobs) catalog.groups

let table = Q.table "fw_job_budget_v1"
let number = Sql_type.int64
let col name = Q.column table name number
let slot = col "slot"
let guard = col "guard"
let a = col "pin_a" and b = col "pin_b" and c = col "pin_c" and d = col "pin_d" and e = col "pin_e"
let slot_key = Q.Key.unique slot
let shape =
  let open Schema.Check in
  [add (make ~name:"fw_job_budget_slot_range" (and_ (value slot Ge 0L) (value slot Le 32L)));
   add (make ~name:"fw_job_budget_guard_zero" (value guard Eq 0L))]

let schema {groups; pin=((av,bv),(cv,(dv,ev)))} =
  let seed slot_number =
    Schema.seed_int64_row table [slot, Int64.of_int slot_number;
      a,av; b,bv; c,cv; d,dv; e,ev] in
  Schema.create_table table (Schema.key_column slot_key ::
    Schema.Default.column guard 0L :: List.map (fun name -> Schema.column name number)
      ["pin_a";"pin_b";"pin_c";"pin_d";"pin_e"]) ::
  shape @ List.map seed (0 :: List.map (fun g -> g.slot) groups)

let fields a b = Q.pair (Q.field a) (Q.field b)
let projection =
  Q.pair (fields a b) (Q.pair (Q.field c) (fields d e))
let read = Q.find table ~params:(S.scalar number) projection ~where:(Q.equal slot (Q.param number))
let lock_slot = Q.lock_key slot_key projection

let pin access catalog choose =
  let* observed = match choose with
    | None -> W.find_opt access read 0L
    | Some group -> W.lock access lock_slot (Int64.of_int group.slot) in
  if observed = Some catalog.pin then Ok () else Error Error.Invalid_config

module C = Queue_storage.Columns
module J = C.Job

let count_held =
  let number = S.scalar number in
  let identity = S.pair (S.scalar C.job_name) number in
  Q.count J.table ~params:(S.pair identity number)
    ~where:(Q.and_
      (Q.and_ (Q.equal J.job_name (Q.left (Q.left (Q.param C.job_name))))
        (Q.equal J.version (Q.left (Q.right (S.scalar C.job_name) (Q.param S.int64)))))
      (Q.equal J.state (Q.right identity (Q.param S.int64))))

let saturated access group =
  let rec count remaining = function
    | [] -> Ok (remaining <= 0L)
    | B.Declare job :: rest ->
        let* observed = W.find access count_held ((D.name job,D.Storage.version job),1L) in
        if observed < 0L || observed > 4096L then Error Error.Invalid_data
        else if observed >= remaining then Ok true
        else count (Int64.sub remaining observed) rest
  in
  count (Int64.of_int group.max_leases) group.jobs

let recovery_only access budgets descriptor =
  let* dedicated = W.login_is access login in
  match dedicated, budgets with
  | true, Some catalog ->
      let group = group_for catalog descriptor in
      let* () = pin access catalog group in
      (match group with None -> Ok false | Some group -> saturated access group)
  | false, None -> Ok false
  | _ -> Error Error.Invalid_config
