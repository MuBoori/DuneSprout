open Framework_db
module Q = Query
module S = Sql_type
module W = Postgres.Work
module Key = Queue_declaration.Batch_key

let ( let* ) = Result.bind

type progress = {succeeded:int; failed:int; cancelled:int}
type header = {
  key:Key.id;
  identity:string;
  members:int;
  jobs:(int * int64) list;
  progress:progress;
}

let capacity = 1024L
let empty = {succeeded=0;failed=0;cancelled=0}
let finished p = p.succeeded + p.failed + p.cancelled
let pending row = row.members - finished row.progress
let job row position = List.assoc_opt position row.jobs
let callback row =
  if pending row <> 0 || row.progress.cancelled > 0 then None else
  let position = if row.progress.failed > 0 then Key.failure else Key.success in
  if Option.is_some (job row position) then Some position else None

let same_plan a b =
  a.key = b.key && a.identity = b.identity && a.members = b.members && a.jobs = b.jobs

let routed_prefix = "rb1:"
let is_routed row = String.starts_with ~prefix:routed_prefix row.identity

let routed_identity ~digest destinations =
  let descriptor (name,version,queue) =
    Printf.sprintf "%s/%d/%s" name version (Queue_declaration.Queue.to_string queue) in
  routed_prefix ^ digest ^ ":" ^ String.concat "," (List.map descriptor destinations)

let routed_member row position =
  match String.split_on_char ':' row.identity with
  | ["rb1";digest;descriptors]
    when String.length digest = 64 &&
         String.for_all (function '0'..'9' | 'a'..'f' -> true | _ -> false) digest ->
      let decode_descriptor descriptor =
        match String.split_on_char '/' descriptor with
        | [name;raw_version;queue] ->
            let* version = Option.to_result ~none:Error.Invalid_data (int_of_string_opt raw_version) in
            if string_of_int version <> raw_version ||
               not (Queue_declaration.valid_identity ~name ~version)
            then Error Error.Invalid_data else
            let* queue = Queue_declaration.Queue.make queue
              |> Result.map_error (fun _ -> Error.Invalid_data) in
            Ok (name,version,queue)
        | _ -> Error Error.Invalid_data in
      let rec decode jobs remaining found =
        match jobs,remaining with
        | [],[] -> Option.to_result ~none:Error.Invalid_data found
        | (slot,_) :: tail, descriptor :: rest ->
            let* item = decode_descriptor descriptor in
            decode tail rest (if slot = position then Some item else found)
        | _ -> Error Error.Invalid_data in
      let* member = decode row.jobs (String.split_on_char ',' descriptors) None in
      Ok (digest,member)
  | _ -> Error Error.Invalid_data

let gate = Q.table "fw_job_batch_gate_v1"
let gate_key = Q.column gate "gate_key" S.int64
let retained = Q.column gate "retained" S.int64
let batches = Q.table "fw_job_batches_v1"
let key_type = S.text ~max_bytes:24 ()
let identity_type = S.text ~max_bytes:1200 ()
let jobs_type = S.text ~max_bytes:220 ()
let batch_key = Q.column batches "batch_key" key_type
let identity = Q.column batches "plan_identity" identity_type
let jobs = Q.column batches "job_ids" jobs_type
let members = Q.column batches "members" S.int64
let succeeded = Q.column batches "succeeded" S.int64
let failed = Q.column batches "failed" S.int64
let cancelled = Q.column batches "cancelled" S.int64
let lock_slot = Q.column batches "lock_slot" S.int64
let number = S.scalar S.int64
let typ = S.scalar
let first scalar = Q.left (Q.param scalar)
let second before scalar = Q.right (typ before) (Q.param scalar)

let install =
  let checked table name column lower upper =
    Schema.Check.(add (make ~name (and_ (value (Q.column table column S.int64) Ge lower)
                                        (value (Q.column table column S.int64) Le upper)))) in
  [Schema.create_table gate [
      Schema.key_column (Q.Key.unique gate_key); Schema.column "retained" S.int64];
   Schema.seed_int64_row gate [gate_key,1L;retained,0L];
   checked gate "fw_job_batch_gate_v1_capacity" "retained" 0L capacity;
   Schema.create_table batches [
      Schema.key_column (Q.Key.unique batch_key); Schema.column "plan_identity" identity_type;
      Schema.column "job_ids" jobs_type; Schema.column "members" S.int64;
      Schema.column "succeeded" S.int64; Schema.column "failed" S.int64;
      Schema.column "cancelled" S.int64; Schema.column "lock_slot" S.int64];
   checked batches "fw_job_batches_v1_member_bound" "members" 2L (Int64.of_int Key.max_members);
   checked batches "fw_job_batches_v1_success_bound" "succeeded" 0L (Int64.of_int Key.max_members);
   checked batches "fw_job_batches_v1_failure_bound" "failed" 0L (Int64.of_int Key.max_members);
   checked batches "fw_job_batches_v1_cancel_bound" "cancelled" 0L (Int64.of_int Key.max_members)]

let charge_lock = Q.lock_key (Q.Key.unique gate_key) (Q.field retained)

let charge =
  let values = S.pair number number in
  let prior p = Q.right number p in
  Q.update gate ~params:(S.pair number values)
    [Q.set retained (first S.int64)]
    ~where:(Q.and_ (Q.equal gate_key (prior (first S.int64)))
                    (Q.equal retained (prior (second S.int64 S.int64))))

let retained_slots access =
  let* observed = W.lock access charge_lock 1L in
  match observed with
  | Some n when n >= 0L && n <= capacity -> Ok n
  | _ -> Error Error.Invalid_data

let count_slot access ~before ~after =
  let* changed = W.exec access charge (after,(1L,before)) in
  if changed = 1 then Ok () else Error Error.Invalid_data

let reserve access =
  let* before = retained_slots access in
  if before = capacity then Ok false else
  let* () = count_slot access ~before ~after:(Int64.succ before) in
  Ok true

let key_params = typ key_type
let counts = S.pair number (S.pair number number)
let count_fields = Q.pair (Q.field succeeded) (Q.pair (Q.field failed) (Q.field cancelled))
let header_fields = Q.pair (Q.pair (Q.field identity) (Q.field jobs))
    (Q.pair (Q.field members) count_fields)
let select = Q.find batches ~params:key_params header_fields
    ~where:(Q.equal batch_key (Q.param key_type))
let lock = Q.lock_key (Q.Key.unique batch_key) header_fields

(* Ten canonical cells, with zero reserved for absent callback positions. *)
let encode_jobs entries =
  List.init (Key.failure+1) (fun index ->
    Option.value ~default:0L (List.assoc_opt index entries) |> Int64.to_string)
  |> String.concat ","

let decode_jobs n raw =
  let cells = String.split_on_char ',' raw in
  if List.compare_length_with cells (Key.failure+1) <> 0 then Error Error.Invalid_data else
  let rec decode index seen entries = function
    | [] -> Ok (List.rev entries)
    | cell :: tail ->
        match Int64.of_string_opt cell with
        | Some 0L when cell = "0" && index >= n -> decode (index+1) seen entries tail
        | Some id when id > 0L && (index < n || index >= Key.max_members) &&
                       Int64.to_string id = cell && not (List.mem id seen) ->
            decode (index+1) (id::seen) ((index,id)::entries) tail
        | _ -> Error Error.Invalid_data in
  decode 0 [] [] cells

let decode key = function
  | None -> Ok None
  | Some ((identity,ids),(members,(succeeded,(failed,cancelled)))) ->
      let bounded n = n >= 0L && n <= members in
      if identity = "" || members < 2L || members > Int64.of_int Key.max_members ||
         not (List.for_all bounded [succeeded;failed;cancelled]) ||
         Int64.add succeeded (Int64.add failed cancelled) > members
      then Error Error.Invalid_data else
      let members = Int64.to_int members in
      let* jobs = decode_jobs members ids in
      let progress = {succeeded=Int64.to_int succeeded;failed=Int64.to_int failed;cancelled=Int64.to_int cancelled} in
      Ok (Some {key;identity;members;jobs;progress})

let get access key =
  let* raw = W.find_opt access select (Key.text key) in
  decode key raw

let hold access key =
  let* raw = W.lock access lock (Key.text key) in
  decode key raw

let insert =
  let immutable = S.pair (typ identity_type) (typ jobs_type) in
  let tail = S.pair number number in
  let rest p = Q.right key_params p in
  let imm p = rest (Q.left p) and count p = rest (Q.right immutable p) in
  let zero = count (second S.int64 S.int64) in
  Q.insert batches ~params:(S.pair key_params (S.pair immutable tail))
    [Q.set batch_key (first key_type);
     Q.set identity (imm (first identity_type));
     Q.set jobs (imm (second identity_type jobs_type));
     Q.set members (count (first S.int64));
     Q.set succeeded zero; Q.set failed zero; Q.set cancelled zero; Q.set lock_slot zero]
    ~returning:(Q.pair (Q.field batch_key) header_fields)

let create access ~key ~identity ~members ~jobs =
  let stored_ids = encode_jobs jobs in
  let* decoded = decode_jobs members stored_ids in
  if decoded <> jobs || members < 2 || members > Key.max_members || identity = ""
  then Error Error.Invalid_data else
  let key_text = Key.text key in
  let expected = key_text,((identity,stored_ids),(Int64.of_int members,(0L,(0L,0L)))) in
  let* stored = W.find access insert (key_text,((identity,stored_ids),(Int64.of_int members,0L))) in
  if stored = expected then Ok {key;identity;members;jobs;progress=empty} else Error Error.Invalid_data

let current = S.pair key_params counts
let guard before =
  let previous p = Q.right before p in
  let counter p = previous (Q.right key_params p) in
  let rest p = Q.right number p in
  Q.and_ (Q.equal batch_key (previous (first key_type)))
    (Q.and_ (Q.equal succeeded (counter (first S.int64)))
      (Q.and_ (Q.equal failed (counter (rest (first S.int64))))
        (Q.equal cancelled (counter (rest (second S.int64 S.int64))))))

let changed = S.pair number number
let settle = Q.update batches ~params:(S.pair changed current)
    [Q.set succeeded (Q.left (first S.int64)); Q.set failed (Q.left (second S.int64 S.int64))]
    ~where:(guard changed)
let cancel = Q.update batches ~params:(S.pair number current)
    [Q.set cancelled (first S.int64)] ~where:(guard number)

let previous row =
  let p = row.progress in
  Key.text row.key,(Int64.of_int p.succeeded,(Int64.of_int p.failed,Int64.of_int p.cancelled))

let settle_member access row ~successful =
  let progress = row.progress in
  if pending row <= 0 then Error Error.Invalid_data else
  let next = if successful then {progress with succeeded=progress.succeeded+1}
    else {progress with failed=progress.failed+1} in
  let* count = W.exec access settle ((Int64.of_int next.succeeded,Int64.of_int next.failed),previous row) in
  if count = 1 then Ok {row with progress=next} else Error Error.Invalid_data

let cancel_pending access row =
  if pending row <= 0 then Error Error.Invalid_data else
  let progress = row.progress in
  let next = {progress with cancelled=progress.cancelled + pending row} in
  let* count = W.exec access cancel (Int64.of_int next.cancelled,previous row) in
  if count = 1 then Ok {row with progress=next} else Error Error.Invalid_data

let remove = Q.delete batches ~params:key_params ~where:(Q.equal batch_key (Q.param key_type))
let retire access reviewed =
  (* The caller has already verified all job IDs are absent with prune markers.
     Serialize capacity changes before locking the retained aggregate. *)
  let* before = retained_slots access in
  let* present = hold access reviewed.key in
  match present with
  | None -> Ok false
  | Some row when before > 0L && pending row = 0 && same_plan row reviewed ->
      let* removed = W.exec access remove (Key.text row.key) in
      if removed <> 1 then Error Error.Invalid_data else
      let* () = count_slot access ~before ~after:(Int64.pred before) in
      Ok true
  | Some _ -> Error Error.Invalid_data
