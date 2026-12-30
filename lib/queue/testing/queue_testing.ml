module D = Queue_declaration
module S = Queue_submission

type recording = {
  job_name:string;
  job_version:int;
  destination:D.Queue.t;
  code:string;
  delay_ms:int64;
}
type error = Invalid_capacity | Invalid_declaration

(* Declaration codecs can invoke application equality functions. Validate outside
   the lock, then serialize acceptance and revocation under the same lock. *)
let record_scope ~capacity ~prepare ~issue ~accepted ~invalid ~closed ~full callback =
  let mutex = Mutex.create () and validator = Atomic.make (Some prepare) in
  let records = ref [] and count = ref 0 in
  let submit request =
    match Atomic.get validator with
    | None -> closed
    | Some validate ->
      let prepared = validate request in
      Mutex.protect mutex (fun () ->
        if Option.is_none (Atomic.get validator) then closed else
        match prepared with
        | None -> invalid
        | Some _ when !count >= capacity -> full
        | Some item ->
          records := item :: !records;
          incr count;
          accepted) in
  let snapshot = ref [] in
  let close () = Mutex.protect mutex (fun () ->
    Atomic.set validator None;
    snapshot := !records;
    records := []) in
  let result = Fun.protect ~finally:close (fun () -> callback (issue submit)) in
  Ok (result,List.rev !snapshot)

let valid_capacity capacity = capacity >= 1 && capacity <= 256

let with_fake ?destination ~capacity registry job callback =
  if not (valid_capacity capacity) then Error Invalid_capacity else
  match Queue_bootstrap.standalone_destination ?destination registry job with
  | Error _ -> Error Invalid_declaration
  | Ok destination ->
      let destination = Option.value destination ~default:D.Queue.default in
      let prepare (operation_id,value,delay_ms) =
        if D.valid_submission_request ~operation_id ~delay_ms then
          Option.map (fun code -> {job_name=D.name job;job_version=D.version job;
                                   destination;code;delay_ms}) (D.Codec.encode (D.codec job) value)
        else None in
      let issue send = Queue_submission_capability.issue (fun ~operation_id value ~delay_ms ->
        send (operation_id,value,delay_ms)) in
      record_scope ~capacity ~prepare ~issue ~accepted:S.Accepted ~invalid:S.Invalid
        ~closed:S.Closed ~full:S.Full callback

module Job_batch = struct
  module Batch = Queue_batch_submission
  module Plan = Queue_bootstrap.Job_batch
  type member = {job_name:string;job_version:int;destination:D.Queue.t;code:string}
  type routing = Default | Named of D.Queue.t option
  type recording = {
    routing:routing; members:member list; on_success:member option; on_failure:member option;
    trace:Framework_core.Trace_id.t option;
  }

  let snapshot routing trace encoded =
    let slots = List.map (fun (Plan.Encoded (slot,job,code,queue)) ->
      slot,{job_name=D.name job;job_version=D.version job;code;
            destination=Option.value ~default:D.Queue.default queue}) encoded in
    {routing;trace;members=List.filter_map (fun (slot,member) ->
        if slot < D.Batch_key.max_members then Some member else None) slots;
     on_success=List.assoc_opt D.Batch_key.success slots;
     on_failure=List.assoc_opt D.Batch_key.failure slots}

  let scope ~capacity ~prepare callback =
    if not (valid_capacity capacity) then Error Invalid_capacity else
    record_scope ~capacity ~prepare ~issue:Queue_submission_capability.bind_batch
      ~accepted:Batch.Recorded ~invalid:Batch.Invalid ~closed:Batch.Closed ~full:Batch.Full callback

  let with_fake ~capacity registry =
    let prepare (r : _ Batch.request) =
      Plan.compile_default registry ~members:r.members ?on_success:r.on_success ?on_failure:r.on_failure ()
      |> Result.to_option |> Option.map (snapshot Default r.trace) in
    scope ~capacity ~prepare

  module Routed = struct
    let with_fake ~capacity registry =
      let prepare (default,(r : _ Batch.request)) =
        Plan.compile_routed registry ?default ~members:r.members ?on_success:r.on_success ?on_failure:r.on_failure ()
        |> Result.to_option |> Option.map (snapshot (Named default) r.trace) in
      scope ~capacity ~prepare
  end
end

module Chain = struct
  module S = Queue_chain_submission
  module Plan = Queue_bootstrap.Chain
  type step = Job_batch.member = {job_name:string;job_version:int;destination:D.Queue.t;code:string}
  type routing = Job_batch.routing = Default | Named of D.Queue.t option
  type recording = {
    routing:routing; steps:step list; on_success:step option; on_failure:step option;
    trace:Framework_core.Trace_id.t option;
  }

  let snapshot trace (plan : Plan.plan) =
    let step (Plan.Encoded (job,code,queue)) =
      {job_name=D.name job;job_version=D.version job;code;destination=Option.value ~default:D.Queue.default queue} in
    let routing = match plan.routing with None -> Default | Some {default} -> Named default in
    {routing;trace;steps=List.map step plan.steps;
     on_success=Option.map step plan.success_callback;on_failure=Option.map step plan.failure_callback}

  let capture plan (request : _ S.request) =
    plan ?on_success:request.on_success ?on_failure:request.on_failure request.steps
    |> Result.to_option |> Option.map (snapshot request.trace)

  let scope ~capacity ~prepare callback =
    if not (valid_capacity capacity) then Error Invalid_capacity else
    record_scope ~capacity ~prepare ~issue:Queue_submission_capability.bind_group
      ~accepted:S.Recorded ~invalid:S.Invalid ~closed:S.Closed ~full:S.Full callback

  let with_fake ~capacity registry =
    scope ~capacity ~prepare:(capture (Plan.plan_with_callbacks registry))

  module Routed = struct
    let with_fake ~capacity registry =
      scope ~capacity ~prepare:(fun (default,request) -> capture (Plan.plan_routed registry ?default) request)
  end
end
