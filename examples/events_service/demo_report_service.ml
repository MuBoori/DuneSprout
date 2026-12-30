open Framework_db
module W = Postgres.Work
module R = Report_repository
module B = Queue_producer.Batch
module D = Queue_declaration
module L = Queue_lifecycle
module P = Demo_report_plan
module Plan = Event_plan
let ( let* ) = Result.bind
let ensure ok = if ok then Ok () else Error Error.Invalid_data

type t = {pool:Postgres.pool; registry:Queue_bootstrap.registry}
type delivery_state = Live of L.phase | Pruned
type delivery = {slot:int; order:int; listener:string; version:int; state:delivery_state; receipt_present:bool}
type outcome = Committed of delivery list | Not_observed | Conflict | Invalid | Full
             | Commit_unknown | Indeterminate | Unavailable

let valid_event_id id = Result.is_ok (D.occurrence_id id)
let definitions = Plan.deliveries P.plan
let event_name = Event_bootstrap.name P.event
let event_version = Int64.of_int (Event_bootstrap.version P.event)

(* Schema version 1 freezes both listener identities. A changed v2 plan must
   keep this decoder when it begins writing its own plan version. *)
let v1_listener = function 0L -> Some "demo.index_report" | 1L -> Some "demo.audit_report" | _ -> None

let v1_entry ~slot ~ordinal ~listener ~version ~job ~job_version =
  v1_listener slot = Some listener && ordinal = slot && version = 1L && job = listener && job_version = version

let bind ~pool registry =
  let compatible d =
    let job = Plan.job d in
    v1_entry ~slot:(Int64.of_int (Plan.slot d)) ~ordinal:(Int64.of_int (Plan.order d))
      ~listener:(Plan.name d) ~version:(Int64.of_int (Plan.version d))
      ~job:(D.name job) ~job_version:(Int64.of_int (D.version job)) in
  if event_name = "demo.report_requested" && event_version = 1L &&
     P.encode P.Summary = "summary" && P.encode P.Count = "count" &&
     List.map Plan.slot definitions = [0;1] && List.for_all compatible definitions &&
     Plan.checked registry P.plan then Ok {pool;registry}
  else Error Queue_bootstrap.Invalid_declaration

let rec map_result f = function
  | [] -> Ok []
  | x :: xs -> let* y = f x in let* ys = map_result f xs in Ok (y :: ys)

let verify_key_owners = Demo_event_store.verify_key_owners

let state access ~job_id ~payload ~pruned ~receipt live =
  let* phase = Demo_event_store.state access ~job_id ~payload ~pruned ~receipt live in
  Ok (match phase with None -> Pruned | Some phase -> Live phase)

let observe access occurrence ~retained ~payload present ((id,saved),(identity,plan)) =
  let* () = ensure (id > 0L && retained > 0L && identity = (event_name,event_version)
                    && plan = (1L,2L) && Option.is_some (P.decode saved)) in
  let* report = W.find_opt access R.request id in
  match report with
  | Some report_id when report_id > 0L ->
      let* rows = W.collect access R.deliveries id in
      let* () = ensure (List.length rows = 2) in
      let verify (((delivery_id,key),(job_id,pruned)),((slot,ordinal),((listener,version),(job,job_version)))) =
        let* () = ensure (delivery_id > 0L && job_id > 0L && v1_entry ~slot ~ordinal ~listener ~version ~job ~job_version) in
        let slot = Int64.to_int slot in
        let* () = ensure (D.delivery_key occurrence ~slot = Some key) in
        let live = List.find_opt (fun (row:B.present) -> row.slot = slot) present in
        let* () = ensure (Option.fold ~none:true ~some:(fun (row:B.present) ->
          D.delivery_key_text row.key = key && row.name = job && row.version = job_version) live) in
        let* receipt = Demo_event_evidence.observe_effect access ~slot ~delivery_id ~report_id in
        let* state = state access ~job_id ~payload:saved ~pruned ~receipt live in
        Ok {slot;order=Int64.to_int ordinal;listener;version=Int64.to_int version;state;receipt_present=receipt} in
      let* deliveries = map_result verify rows in
      let slots = List.map (fun row -> row.slot) deliveries in
      let* () = ensure (slots = [0;1] && List.for_all (fun (row:B.present) -> List.mem row.slot slots) present) in
      let* () = verify_key_owners access occurrence (Some id) slots in
      Ok (if payload = saved then Committed deliveries else Conflict)
  | _ -> Error Error.Invalid_data

let append access ~occurrence ~payload ~retained inserted =
  let count = List.length definitions in
  let* () = ensure (List.length inserted = count) in
  let* id = R.create access ~key:(D.occurrence_text occurrence) ~event_name ~event_version
    ~payload ~count:(Int64.of_int count) ~retained in
  let record definition =
    let slot = Plan.slot definition and order = Plan.order definition in
    match List.find_opt (fun (row:B.inserted) -> row.slot = slot) inserted with
    | None -> Error Error.Invalid_data
    | Some row ->
        let job = Plan.job definition and listener = Plan.name definition and version = Plan.version definition in
        let key = D.delivery_key_text row.key in
        let* () = ensure (D.delivery_key occurrence ~slot = Some key && row.job_id > 0L) in
        let* () = R.record access ~occurrence:id ~slot ~order ~listener ~version ~job:(D.name job)
          ~job_version:(D.version job) ~key ~job_id:row.job_id in
        Ok {slot;order;listener;version;state=Live L.Waiting;receipt_present=false} in
  Result.map (fun rows -> Committed rows) (map_result record definitions)

let run ~trace ~publish service ~event_id mode =
  match D.occurrence_id event_id with
  | Error _ -> Invalid
  | Ok occurrence ->
      let payload = P.encode mode in
      let full = ref false in
      let run_work work =
        let join f = W.with_access ~pool:service.pool work f in
        let prepare () = join (fun access ->
          let* retained = R.acquire access in
          let* found = W.find_opt access R.occurrence event_id in Ok (retained,found)) in
        let decide (retained,found) present = match found with
          | Some header ->
              let* outcome = join (fun access -> observe access occurrence ~retained ~payload present header) in
              Ok (B.Observe outcome)
          | None ->
              let* () = ensure (present = []) in
              let* () = join (fun access -> verify_key_owners access occurrence None []) in
              if not publish then Ok (B.Observe Not_observed)
              else if retained = R.capacity then Ok (B.Observe Full)
              else
                let deliveries = List.map (fun d -> B.Delivery (Plan.job d,mode)) definitions in
                let* plan = B.plan service.registry deliveries in
                Ok (B.Append (plan,fun rows -> join (fun access -> append access ~occurrence ~payload ~retained rows))) in
        let batch = match trace with None -> B.run | Some trace -> B.run_traced ~trace in
        match batch ~pool:service.pool ~work ~registry:service.registry ~occurrence ~prepare ~decide with
        | Ok result -> Ok result
        | Error B.Full -> full := true; Error Error.Busy
        | Error (B.Database error) -> Error error in
      match Postgres.Unit_of_work.run (Postgres.unit_of_work service.pool) run_work with
      | Ok outcome -> outcome
      | Error _ when not publish -> Indeterminate
      | Error Error.Commit_unknown -> Commit_unknown
      | Error Error.Busy when !full -> Full
      | Error (Error.Invalid_data | Error.Conflict) -> Indeterminate
      | Error _ -> Unavailable

let publish = run ~trace:None ~publish:true
let publish_traced ~trace = run ~trace:(Some trace) ~publish:true
let status = run ~trace:None ~publish:false
