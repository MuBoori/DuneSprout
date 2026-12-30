(* One-shot suspension faults in the copied worker only. Let the scheduler
   finish an injected suspension exactly once; a later notification for a
   failed registration has no live continuation to resume. *)
include Eio

type stage = Before_registration | After_registration
let pending = Domain.DLS.new_key (fun () -> ref None)
let arm stage = (Domain.DLS.get pending) := Some stage

let fail_first_suspend stage fn =
  let injected = ref false in
  Effect.Deep.try_with fn () {
    effc = fun (type a) (eff : a Effect.t) -> match eff with
      | Eio.Private.Effects.Suspend register when not !injected ->
        Some (fun (k : (a, unit) Effect.Deep.continuation) ->
          injected := true;
          (match stage with
           | Before_registration -> ()
           | After_registration ->
             Eio.Private.Suspend.enter_unchecked "test registration" (fun ctx enqueue ->
               register ctx (fun _ -> ());
               enqueue (Ok ())));
          Effect.Deep.discontinue k Out_of_memory)
      | _ -> None
  }

module Fiber = struct
  include Eio.Fiber
  let fork ~sw fn =
    let next = Domain.DLS.get pending in
    match !next with
    | None -> Eio.Fiber.fork ~sw fn
    | Some stage ->
      next := None;
      Eio.Fiber.fork ~sw (fun () -> fail_first_suspend stage fn)
end

let fail_claim = Domain.DLS.new_key (fun () -> ref false)
type wake_fault = Before_wake | After_wake of (unit -> unit)
let fail_wake = Domain.DLS.new_key (fun () -> ref None)
let arm_claim () = (Domain.DLS.get fail_claim) := true
let arm_wake () = (Domain.DLS.get fail_wake) := Some Before_wake
let arm_after_wake observe = (Domain.DLS.get fail_wake) := Some (After_wake observe)

module Condition = struct
  include Eio.Condition
  let loop_no_mutex condition claim =
    let next = Domain.DLS.get fail_claim in
    let inject = !next in
    next := false;
    Eio.Condition.loop_no_mutex condition (fun () ->
      match claim () with
      | Some _ when inject -> raise Out_of_memory
      | result -> result)

  let broadcast condition =
    let next = Domain.DLS.get fail_wake in
    match !next with
    | None -> Eio.Condition.broadcast condition
    | Some Before_wake -> next := None; raise Out_of_memory
    | Some (After_wake observe) ->
      next := None;
      Eio.Condition.broadcast condition;
      observe ();
      raise Out_of_memory
end
