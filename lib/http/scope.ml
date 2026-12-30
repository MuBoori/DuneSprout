type t = { domain : Domain.id; id : unit ref }
exception Invalid_scope

type phase = Reading | Handling of Eio.Switch.t | Draining | Writing | Closed
type origin = {
  outer : Eio.Cancel.t;
  clock : Eio.Time.Mono.ty Eio.Time.Mono.t;
  expires : Mtime.t;
}
type state = {
  domain : Domain.id;
  trace : Framework_core.Trace_id.t option;
  logger : Framework_core.Scoped_log.t option;
  id : unit ref;
  mutable phase : phase;
  mutable origin : origin option;
  mutable consumed : bool;
  mutable handler_failed : bool;
}

let key : state Eio.Fiber.key = Eio.Fiber.create_key ()

let resolve (witness : t) =
  if witness.domain <> Domain.self () then raise Invalid_scope;
  match Eio.Fiber.get key with
  | Some state when state.id == witness.id -> state
  | _ -> raise Invalid_scope
  | exception Effect.Unhandled _ -> raise Invalid_scope (* No current Eio fiber. *)

let check_live state =
  match state.origin with
  | None -> raise Invalid_scope
  | Some { outer; clock; expires } ->
      Eio.Cancel.check outer;
      Eio.Fiber.check ();
      if Mtime.compare (Eio.Time.Mono.now clock) expires >= 0 then raise Eio.Time.Timeout

let with_request ?trace ?log_sink ~clock ~expires fn =
  Eio.Cancel.sub @@ fun outer ->
  let witness = { domain = Domain.self (); id = ref () } in
  let origin = { outer; clock = (clock :> Eio.Time.Mono.ty Eio.Time.Mono.t); expires } in
  let allow () =
    match resolve witness with
    | {phase=Handling _; _} as state -> check_live state; true
    | _ -> false
    | exception Invalid_scope -> false in
  let logger = Option.map (fun sink ->
    Framework_core.Scoped_log.Adapter.logger_with_errors ~on_error:Http_error.raise_fatal sink ~source:Http ~trace ~allow) log_sink in
  let state = { domain = witness.domain; trace; logger; id = witness.id; phase = Reading; origin = Some origin;
                consumed = false; handler_failed = false } in
  Framework_request_context.with_request key state @@ fun () ->
  Fun.protect (fun () -> check_live state; fn witness)
    ~finally:(fun () -> state.phase <- Closed; state.origin <- None)

let with_handler witness fn =
  let state = resolve witness in
  (match state.phase with Reading -> check_live state | _ -> raise Invalid_scope);
  let result = Eio.Switch.run (fun sw ->
    state.phase <- Handling sw;
    Fun.protect fn ~finally:(fun () ->
      (* Revoke before the switch begins cancelling and joining daemons. An
         externally inherited binding may already have been closed. *)
      if state.phase <> Closed then state.phase <- Draining)) in
  (match state.phase with Draining -> check_live state | _ -> raise Invalid_scope);
  state.phase <- Writing;
  result

let handler_switch witness =
  let state = resolve witness in
  match state.phase with
  | Handling sw -> check_live state; Eio.Switch.check sw; sw
  | _ -> raise Invalid_scope

let current read =
  match Eio.Fiber.get key with
  | Some state when state.domain = Domain.self () ->
      (match state.phase with Handling _ -> check_live state; read state | _ -> None)
  | _ -> None
  | exception Effect.Unhandled _ -> None

let current_trace () = current (fun state -> state.trace)
let current_logger () = current (fun state -> state.logger)

let check_handling witness = ignore (handler_switch witness)
let mark_handler_failure witness = (resolve witness).handler_failed <- true
let handler_failed witness = (resolve witness).handler_failed
let fork_handler_daemon witness fn = Eio.Fiber.fork_daemon ~sw:(handler_switch witness) fn

type service_error = Closed
type ('input,'output) service = {
  scope:t;
  mutable operation:('input -> 'output) option;
}

let with_service scope operation use =
  check_handling scope;
  let service = {scope;operation=Some operation} in
  Fun.protect (fun () -> use service) ~finally:(fun () -> service.operation <- None)

let service_value service =
  if Domain.self () <> service.scope.domain || Option.is_none service.operation then Error Closed
  else
    match check_handling service.scope with
    | () -> Option.to_result ~none:Closed service.operation
    | exception Invalid_scope -> Error Closed

let call_service service input =
  match service_value service with
  | Error _ as error -> error
  | Ok operation ->
      let output = operation input in
      Result.map (fun _ -> output) (service_value service)

let writing_state witness =
  let state = resolve witness in
  match state.phase with
  | Writing -> check_live state; state
  | _ -> raise Invalid_scope

let check_writing witness = ignore (writing_state witness)

let consume_bound witness =
  let state = writing_state witness in
  if state.consumed then raise Invalid_scope;
  state.consumed <- true
