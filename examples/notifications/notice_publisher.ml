open Framework_db
module A = Account_service.Recipient
module B = Queue_producer.Batch
module D = Queue_declaration
module E = Demo_event_store
module C = Notice_capability
module R = Notice_publication_repository
module W = Postgres.Work
module P = Notice_plan
let ( let* ) = Result.bind
let ensure = R.ensure
type t = {pool:Postgres.pool; runtime:Framework_crypto.runtime; registry:Queue_bootstrap.registry}
let event_name = "demo.account_notice_requested"
let listener = "demo.deliver_inbox_notice"
let bind ~pool ~runtime registry =
  if Event_plan.checked registry P.plan && Event_bootstrap.name P.event = event_name &&
     Event_bootstrap.version P.event = 1 && List.map Event_plan.slot (Event_plan.deliveries P.plan) = [0] &&
     Event_plan.slot P.delivery = 0 && Event_plan.order P.delivery = 0 &&
     Event_plan.name P.delivery = listener && Event_plan.version P.delivery = 1 &&
     D.name P.job = listener && D.version P.job = 1 then Ok {pool;runtime;registry}
  else Error Queue_bootstrap.Invalid_declaration

module Occurrence = Framework_crypto.Purpose(struct let name = "notification.occurrence.v1" end)()
module Request = Framework_crypto.Purpose(struct let name = "notification.browser_request.v1" end)()
let fresh_hex runtime purpose length =
  let module T = Framework_crypto.Token in
  let* digest = Result.bind (T.create runtime purpose) (T.digest runtime)
    |> Result.map_error (fun _ -> C.Unavailable) in
  match Base64.decode ~pad:false ~alphabet:Base64.uri_safe_alphabet (T.digest_to_string digest) with
  | Ok bytes when String.length bytes = 32 ->
      let hex = "0123456789abcdef" in
      Ok (String.init length (fun i -> let byte = Char.code bytes.[i / 2] in
        hex.[if i mod 2 = 0 then byte lsr 4 else byte land 15]))
  | _ -> Error C.Unavailable

let fresh_occurrence runtime =
  let* wire = fresh_hex runtime Occurrence.value 24 in
  Result.map_error (fun _ -> C.Unavailable) (D.occurrence_id wire)

let fresh_request service =
  let* wire = fresh_hex service.runtime Request.value 32 in
  Option.to_result ~none:C.Unavailable (C.request_id_of_string wire)

type observed = Known of C.id | Absent | Mismatch | At_capacity | Winner
let error : Error.t -> C.error = function
  | Not_found -> Denied | Commit_unknown -> Commit_unknown | Invalid_data | Conflict -> Indeterminate
  | Closed | Concurrent_use | Nested_transaction | Rollback_only -> Closed
  | Invalid_config | Unsafe_role | Busy | Timeout | Database | Unsupported_version -> Unavailable

let observe access (row:R.row) ~retained ~content present header =
  let code = C.encode row.content in
  let* () = ensure (retained > 0L &&
    header = Some ((row.occurrence_id,code),((event_name,1L),(1L,1L)))) in
  let* deliveries = W.collect access E.deliveries row.occurrence_id in
  match deliveries with
  | [(((delivery_id,key),(job_id,pruned)),((0L,0L),((name,1L),(job,1L))))] ->
      let* () = ensure (delivery_id = row.delivery_id && job_id > 0L && name = listener &&
        job = listener && D.delivery_key row.occurrence ~slot:0 = Some key) in
      let* live = match present with
        | [] -> Ok None
        | [(p:B.present)] when p.slot = 0 && D.delivery_key_text p.key = key &&
                                p.name = job && p.version = 1L -> Ok (Some p)
        | _ -> Error Error.Invalid_data in
      let* () = E.verify_key_owners access row.occurrence (Some row.occurrence_id) [0] in
      let* receipt = R.evidence access row in
      let* _state = E.state access ~job_id ~payload:code ~pruned ~receipt live in
      Ok (if row.content = content then Known row.public else Mismatch)
  | _ -> Error Error.Invalid_data

let append access ~occurrence ~recipient_id ~request ~content ~public ~retained = function
  | [(row:B.inserted)] when row.slot = 0 && row.job_id > 0L &&
                            D.delivery_key occurrence ~slot:0 = Some (D.delivery_key_text row.key) ->
      let* occurrence_id = E.create_occurrence access ~key:(D.occurrence_text occurrence) ~event_name
        ~event_version:1L ~payload:(C.encode content) ~count:1L ~retained in
      let* delivery_id = E.record_delivery access ~occurrence:occurrence_id ~slot:0 ~order:0 ~listener
        ~version:1 ~job:listener ~job_version:1 ~key:(D.delivery_key_text row.key) ~job_id:row.job_id in
      let* () = R.record access ~recipient_id ~occurrence_id ~delivery_id ~request ~public ~content in
      Ok (Known public)
  | _ -> Error Error.Invalid_data

let run service grant ~request ~content occurrence fresh =
  let pool = service.pool and registry = service.registry and full = ref false in
  let result = A.run grant (fun work ->
    let join f = W.with_access ~pool work f in
    let prepare () =
      let* retained = join E.acquire in
      A.with_owner ~pool ~work grant (fun ~recipient_id -> join (fun access ->
        let* row = R.lookup access ~recipient_id ~request in
        let* count = R.count access ~recipient_id in
        let* header = W.find_opt access E.occurrence (D.occurrence_text occurrence) in
        Ok (recipient_id,retained,row,count,header))) in
    let decide (recipient_id,retained,row,count,header) present = match row with
      | Some row when D.occurrence_text row.R.occurrence <> D.occurrence_text occurrence -> Ok (B.Observe Winner)
      | Some row ->
          let* result = join (fun access -> observe access row ~retained ~content present header) in
          Ok (B.Observe result)
      | None ->
          let* () = ensure (header = None && present = []) in
          let* () = join (fun access -> E.verify_key_owners access occurrence None []) in
          match fresh with
          | None -> Ok (B.Observe Absent)
          | Some _ when count = 64 || retained = E.capacity -> Ok (B.Observe At_capacity)
          | Some public ->
              let* plan = B.plan registry [B.Delivery (P.job,content)] in
              Ok (B.Append (plan,fun inserted ->
                join (fun access -> append access ~occurrence ~recipient_id ~request ~content ~public ~retained inserted))) in
    match B.run ~pool ~work ~registry ~occurrence ~prepare ~decide with
    | Ok result -> Ok result
    | Error B.Full -> full := true; Error Error.Busy
    | Error (B.Database error) -> Error error) in
  Result.map_error (fun e -> if e = Error.Busy && !full then C.Full else error e) result

let lookup service grant request =
  let pool = service.pool in
  A.run grant (fun work -> A.with_owner ~pool ~work grant (fun ~recipient_id ->
    W.with_access ~pool work (fun access -> R.lookup access ~recipient_id ~request)))
  |> Result.map_error error

let allows_content service (grant : A.read A.grant) request content =
  Result.map (function None -> true | Some row -> row.R.content = content)
    (lookup service grant request)

let interpret = function
  | Known public -> Ok (Some public)
  | Absent -> Ok None
  | At_capacity -> Error C.Full
  | Mismatch -> Error C.Conflict
  | Winner -> Error C.Indeterminate

let reconcile service grant request content =
  let* own = lookup service grant request in
  match own with
  | None -> Ok None
  | Some row ->
      let* observed = run service grant ~request ~content row.R.occurrence None in
      interpret observed

let publish service grant request content =
  let* own = lookup service grant request in
  let* occurrence,public = match own with
    | Some row -> Ok (row.R.occurrence,None)
    | None ->
        let* occurrence = fresh_occurrence service.runtime in
        let* public = C.fresh_id service.runtime in Ok (occurrence,Some public) in
  let* observed = run service grant ~request ~content occurrence public in
  (* A concurrent accepted request chose another private occurrence. Read it
     through a new authorized unit; never issue a second enqueue. *)
  let* confirmed = match observed with Winner -> reconcile service grant request content | result -> interpret result in
  match confirmed with Some id -> Ok id | None -> Error C.Indeterminate

let with_sender service grant =
  C.with_sender ~publish:(publish service grant) ~publication:(reconcile service grant)
