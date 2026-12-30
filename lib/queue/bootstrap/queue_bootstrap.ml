module D = Queue_declaration

type declaration = Declare : 'a D.job -> declaration
type handler_result = Done | Retry | Reject
type 'a context = { record : unit -> bool; trace : Framework_core.Trace_id.t option; logger : Framework_core.Scoped_log.t option }
let trace context = context.trace
let logger context = context.logger
let record_receipt context = context.record ()
type invocation = active:(unit -> bool) -> record:(unit -> bool) ->
  logger:Framework_core.Scoped_log.t option -> handler_result
type prepared = trace:Framework_core.Trace_id.t option -> enter:(invocation -> handler_result) -> handler_result
type binding = Bind : 'a D.job * ('a -> prepared) -> binding
type registry_error = Invalid_declaration | Duplicate_job | Missing_handler

module Jobs = Map.Make (struct
  type t = string * int
  let compare (left, v) (right, w) =
    match String.compare left right with 0 -> Int.compare v w | order -> order
end)

type registry = binding Jobs.t
let bind job handler = Bind (job, fun value ~trace ~enter ->
  enter (fun ~active:_ ~record ~logger -> handler {record;trace;logger} value))

module Lifecycle = struct
  include Framework_core.Provider_plan.Make (struct
    type t = Eio.Switch.t
    let run use = Eio.Switch.run use
    let check = Eio.Switch.check
    let on_release = Eio.Switch.on_release
    let rec propagate_release_error = function
      | Out_of_memory | Stack_overflow | Sys.Break | Eio.Cancel.Cancelled _ -> true
      | Eio.Exn.Multiple causes -> List.exists (fun (cause,_) -> propagate_release_error cause) causes
      | _ -> false
  end)

  exception Provider_failed of error
  type service_error = Closed
  type ('input,'output) service = {
    owner : Eio.Private.Fiber_context.t;
    domain : Domain.id;
    operation : ((unit -> bool) * ('input -> 'output)) option Atomic.t;
  }

  let open_operation service =
    if Domain.self () <> service.domain then Error Closed else
    match Atomic.get service.operation with
    | None -> Error Closed
    | Some (active,operation) ->
        match Effect.perform Eio.Private.Effects.Get_context with
        | context when context == service.owner && active () -> Eio.Fiber.check (); Ok operation
        | _ -> Error Closed
        | exception Effect.Unhandled _ -> Error Closed

  let call service input =
    Result.bind (open_operation service) (fun operation ->
      let output = operation input in
      Result.map (fun _ -> output) (open_operation service))

  let bind_job job ~provider handler = Bind (job, fun payload ~trace ~enter ->
    let use operation = enter (fun ~active ~record ~logger ->
      let owner = Effect.perform Eio.Private.Effects.Get_context in
      let service = {owner; domain=Domain.self (); operation=Atomic.make (Some (active,operation))} in
      Fun.protect ~finally:(fun () -> Atomic.set service.operation None) (fun () ->
        handler service {record;trace;logger} payload)) in
    match run_detailed (provider payload) use with
    | (Ok _ | Error (Unavailable_provider _)), Some name ->
        raise (Provider_failed (Cleanup_failed name))
    | Ok disposition, None -> disposition
    | Error (Unavailable_provider _), None -> Retry
    | Error error, _ -> raise (Provider_failed error))
end
let key job = D.name job, D.version job
let declarations r = List.map (fun (_, Bind (job, _)) -> Declare job) (Jobs.bindings r)
let registered_jobs r = List.map fst (Jobs.bindings r)

let registry declarations bindings =
  let rec collect jobs = function
    | [] -> Ok jobs
    | (Declare job as declaration) :: rest ->
        let k = key job in
        if Jobs.mem k jobs then Error Duplicate_job
        else collect (Jobs.add k declaration jobs) rest in
  let rec attach declared registered = function
    | [] ->
        if Jobs.cardinal declared = Jobs.cardinal registered then Ok registered
        else Error Missing_handler
    | (Bind (job, _) as binding) :: rest ->
        let k = key job in
        if Jobs.mem k registered then Error Duplicate_job else
        match Jobs.find_opt k declared with
        | Some (Declare original) when D.same_declaration job original ->
            attach declared (Jobs.add k binding registered) rest
        | _ -> Error Invalid_declaration in
  if List.compare_length_with declarations 64 > 0 || List.compare_length_with bindings 64 > 0
  then Error Invalid_declaration
  else Result.bind (collect Jobs.empty declarations) (fun declared -> attach declared Jobs.empty bindings)

let contains registry job = match Jobs.find_opt (key job) registry with
  | Some (Bind (original, _)) -> D.same_declaration original job
  | None -> false

let standalone_destination ?destination registry job =
  if not (contains registry job) || D.delivery_slot job <> None || D.chain_job job || D.batch_job job
  then Error Invalid_declaration else
  match D.routing job with
  | None -> if Option.is_none destination then Ok None else Error Invalid_declaration
  | Some routes ->
      let queue = Option.value destination ~default:routes.default in
      if List.mem queue routes.allowed then Ok (Some queue) else Error Invalid_declaration

let prepare_attempt registry job payload = match Jobs.find_opt (key job) registry with
  | Some (Bind (original, prepare)) when D.same_declaration original job ->
      let decoded = D.Codec.decode (D.codec original) payload in
      if Option.is_none (D.delivery_slot original) then Option.map prepare decoded else
      Option.map (fun value ~trace ~enter ->
        Framework_request_context.for_listener (fun () -> prepare value ~trace ~enter)) decoded
  | _ -> None

let prepare_scoped registry job payload =
  Option.map (fun run ~record ~trace ~logger ->
    run ~trace ~enter:(fun invoke -> invoke ~active:(fun () -> true) ~record ~logger))
    (prepare_attempt registry job payload)

let prepare_traced registry job payload =
  Option.map (fun handle ~record ~trace -> handle ~record ~trace ~logger:None)
    (prepare_scoped registry job payload)

let prepare registry job payload =
  Option.map (fun handle ~record -> handle ~record ~trace:None)
    (prepare_traced registry job payload)

let encode_default registry ~accepts job value =
  if not (accepts job && D.routing job = None && contains registry job)
  then Error Invalid_declaration else
  Option.to_result ~none:Invalid_declaration (D.Codec.encode (D.codec job) value)

let encode_routed registry ~accepts ~default ~override job value =
  match D.routing job with
  | Some routing when accepts job && contains registry job ->
      let destination = match override, default with
        | Some queue,_ | None,Some queue -> queue
        | None,None -> routing.default in
      if not (List.mem destination routing.allowed) then Error Invalid_declaration else
      Option.map (fun code -> code,destination) (D.Codec.encode (D.codec job) value)
      |> Option.to_result ~none:Invalid_declaration
  | _ -> Error Invalid_declaration

module Job_batch = struct
  module Key = D.Batch_key
  module S = Queue_batch_submission
  type encoded = Encoded : int * 'a D.job * string * D.Queue.t option -> encoded
  let ( let* ) = Result.bind

  let compile ~encode ~members ?on_success ?on_failure () =
    if List.compare_length_with members 2 < 0 || List.compare_length_with members Key.max_members > 0
    then Error Invalid_declaration else
    let entries = List.mapi (fun i step -> i,step) members @
      List.filter_map Fun.id [Option.map (fun step -> Key.success,step) on_success;
                              Option.map (fun step -> Key.failure,step) on_failure] in
    let rec items done_ = function
      | [] -> Ok (List.rev done_)
      | (slot, step) :: tail ->
          let* entry = encode slot step in
          items (entry :: done_) tail in
    items [] entries

  let compile_default registry ~members ?on_success ?on_failure () =
    let encode slot (S.Step (job,value)) =
      let* payload = encode_default registry ~accepts:D.batch_job job value in
      Ok (Encoded (slot,job,payload,None)) in
    compile ~encode ~members ?on_success ?on_failure ()

  let compile_routed registry ?default ~members ?on_success ?on_failure () =
    let encode slot (S.Routed.Step (job,value,override)) =
      let* payload,destination = encode_routed registry ~accepts:D.batch_job ~default ~override job value in
      Ok (Encoded (slot,job,payload,Some destination)) in
    compile ~encode ~members ?on_success ?on_failure ()
end

module Chain = struct
  module Key = D.Chain_key
  module S = Queue_chain_submission
  let ( let* ) = Result.bind
  type encoded = Encoded : 'a D.job * string * D.Queue.t option -> encoded
  type routing = {default:D.Queue.t option}
  type plan = {
    steps:encoded list;
    success_callback:encoded option;
    failure_callback:encoded option;
    routing:routing option;
  }

  let compile_plan ~encode ?routing ?on_success ?on_failure steps =
    let optional = function None -> Ok None | Some entry -> Result.map Option.some (encode entry) in
    if List.compare_length_with steps 2 < 0 || List.compare_length_with steps Key.max_steps > 0
    then Error Invalid_declaration else
    let rec members encoded = function
      | [] -> Ok (List.rev encoded)
      | step :: rest ->
          let* step = encode step in
          members (step::encoded) rest in
    let* steps = members [] steps in
    let* success_callback = optional on_success in
    let* failure_callback = optional on_failure in
    Ok {steps;success_callback;failure_callback;routing}

  let plan_with_callbacks registry ?on_success ?on_failure steps =
    let encode (S.Step (job,value)) =
      let* payload = encode_default registry ~accepts:D.chain_job job value in
      Ok (Encoded (job,payload,None)) in
    compile_plan ~encode ?on_success ?on_failure steps

  let plan_routed registry ?default ?on_success ?on_failure steps =
    let encode (S.Routed.Step (job,value,override)) =
      let* payload,destination = encode_routed registry ~accepts:D.chain_job ~default ~override job value in
      Ok (Encoded (job,payload,Some destination)) in
    compile_plan ~encode ~routing:{default} ?on_success ?on_failure steps
end
