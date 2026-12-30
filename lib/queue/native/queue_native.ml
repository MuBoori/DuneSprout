open Framework_db
module B = Queue_bootstrap
module D = Queue_declaration
module P = Queue_producer
module W = Queue_worker
let ( let* ) = Result.bind
type handler = Postgres.Work.access -> operation_id:string -> job_id:int64 ->
  (unit, Error.t) result
type job = { declaration:unit D.job; handle:handler }

let job ~name ~version ~handle =
  let check = function Ok x -> x | Error _ -> invalid_arg "invalid native job declaration" in
  (* Bind the immutable intent to this exact handler version, even when two
     handlers have the same unit input. *)
  let codec = check (D.Codec.enum [(), name ^ ":" ^ string_of_int version] ~equal:Unit.equal) in
  {declaration=check (D.declare ~name ~version ~codec); handle}

let schema = Native_schema.actions
let registry jobs declarations bindings =
  let declare j = B.Declare j.declaration in
  let bind j = B.bind j.declaration (fun context () ->
    if B.record_receipt context then B.Done else B.Retry) in
  B.registry (List.map declare jobs @ declarations) (List.map bind jobs @ bindings)

let checked r = Result.map_error (fun _ -> Error.Invalid_config) r
let producer jobs pool job =
  let* registry = checked (registry jobs [] []) in
  checked (P.bind ~pool registry job.declaration Native_store.adapter)

let dispatch jobs ~pool ~work job ~operation_id =
  Postgres.Work.guard ~pool work (fun () ->
    let* producer = producer jobs pool job in
    let* key = P.operation_id operation_id in
    let* delay = P.delay 0L in
    P.with_admission producer ~work (fun admission ->
      let* id = P.enqueue producer admission ~work key ~delay () in
      Ok (P.job_id_to_int64 id)))

(* Partially applied once by App_jobs. Read with the caller's scoped access,
   without another pool checkout or a nested transaction. *)
let receipt_present jobs =
  let registered = checked (registry jobs [] []) in
  fun access job ~operation_id ~job_id ->
    let* registry = registered in
    if not (B.contains registry job.declaration) then Error Error.Invalid_config
    else if job_id <= 0L || not (P.valid_request ~operation_id ~delay_ms:0L)
    then Error Error.Invalid_data
    else
      let* found = Native_store.lookup access ~operation_id in
      match found with
      | Some evidence when evidence.job_id = job_id &&
          evidence.requested_delay_ms = 0L && Option.is_none evidence.pruned_job_id &&
          Option.is_some (D.Codec.decode (D.codec job.declaration) evidence.encoded_mode) ->
          Ok evidence.receipt_present
      | _ -> Error Error.Invalid_data

let standalone action jobs ~pool job ~operation_id =
  match producer jobs pool job with
  | Error _ -> P.Invalid
  | Ok producer -> action producer ~operation_id () ~delay_ms:0L
let dispatch_now = standalone P.submit
let status = standalone P.status

let work_once jobs ~pool ~name ~version =
  let* registry = checked (registry jobs [] []) in
  let register j = W.Register (j.declaration, Native_store.prepare j.handle) in
  let* worker = checked (W.create ~pool registry (List.map register jobs)) in
  let* poll = W.claim_one worker ~name ~version in
  let finish result label = match result with
    | W.Current -> Ok label | Lost -> Error Error.Conflict in
  match poll with
  | W.Empty -> Ok "empty"
  | Terminalized -> Ok "terminalized"
  | Repair_required -> Error Error.Invalid_data
  | Acquired lease ->
      let* outcome = W.perform lease in
      match outcome with
      | W.Ownership_lost -> Error Error.Conflict
      | Handled Done ->
          let* result = W.settle lease `Succeeded in finish result "done"
      | Handled Reject ->
          let* result = W.settle lease `Rejected in finish result "rejected"
      | Handled Retry ->
          let* result = W.release lease in finish result "retry"
