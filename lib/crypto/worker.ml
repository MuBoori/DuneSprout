let valid_bounds ~workers ~max_waiting =
  workers >= 1 && workers <= 4 && max_waiting >= 0 && max_waiting <= 64

module Admission = struct
  type t = {
    available : int Atomic.t;
    claim_lock : Mutex.t;
    returned : Eio.Condition.t;
    capacity : int;
    admitted : int Atomic.t;
  }

  let create ~workers ~max_waiting =
    if not (valid_bounds ~workers ~max_waiting) then Error Error.Invalid_input
    else Ok {
      available = Atomic.make workers; claim_lock = Mutex.create (); returned = Eio.Condition.create ();
      capacity = workers + max_waiting; admitted = Atomic.make 0;
    }

  let rec reserve t =
    let used = Atomic.get t.admitted in
    if used >= t.capacity then false
    else if Atomic.compare_and_set t.admitted used (used + 1) then true
    else reserve t

  let acquire t mark_owned =
    let rec claim_locked () =
      let free = Atomic.get t.available in
      if free = 0 then None
      else if Atomic.compare_and_set t.available free (free - 1) then (
        mark_owned ();
        Some ())
      else claim_locked ()
    in
    let claim () = Mutex.protect t.claim_lock claim_locked in
    (* Register before the retry so a concurrent release cannot be missed.
       A failed waiter has no permit debt. Once the CAS succeeds, record
       ownership before returning through condition-wait cleanup. *)
    match claim () with
    | Some () -> ()
    | None -> Eio.Condition.loop_no_mutex t.returned claim

  let notify t =
    match Eio.Condition.broadcast t.returned with
    | () -> ()
    | exception ex ->
      (* The permit is already available. Another broadcast can wake registered
         peers after an early notification failure. A scheduler failure partway
         through wakeup offers no such guarantee; surface the original error. *)
      let bt = Printexc.get_raw_backtrace () in
      (match Eio.Condition.broadcast t.returned with () | exception _ -> ());
      Printexc.raise_with_backtrace ex bt

  let commit_delivery t commit =
    (* An awakened peer must check availability under the same lock. If
       notification raises, the service still owns the result and its permit.
       Its acknowledged service fiber will dispose and return capacity. *)
    Mutex.protect t.claim_lock (fun () -> Eio.Condition.broadcast t.returned; commit ())
end

type t = {
  owner : Domain.id;
  scope : Eio.Switch.t;
  switch : Eio.Switch.t;
  executor : Eio.Executor_pool.t;
  admission : Admission.t option;
  capacity : int;
  mutable admitted : int;
  mutable open_ : bool;
}

let check t =
  if Domain.self () <> t.owner then Error Error.Closed
  else if not t.open_
    || Option.is_some (Eio.Switch.get_error t.scope)
    || Option.is_some (Eio.Switch.get_error t.switch)
  then Error Error.Closed
  else Ok ()

let with_pool ~domain_mgr ?admission ~workers ~max_waiting f =
  if not (valid_bounds ~workers ~max_waiting) then
    Error Error.Invalid_input
  else
    Eio.Switch.run ~name:"crypto runtime" @@ fun outer ->
    let ready, started = Eio.Promise.create () in
    let stopping, stop = Eio.Promise.create () in
    Fun.protect
      ~finally:(fun () ->
        Option.iter (fun t -> t.open_ <- false) (Eio.Promise.peek ready);
        Eio.Promise.resolve stop ())
      (fun () ->
        Eio.Fiber.fork ~sw:outer (fun () ->
          (* The parent waits for this fiber, but its cancellation must not
             stop an executor until all accepted jobs have finished. *)
          Eio.Switch.run_protected ~name:"crypto service" @@ fun switch ->
          let executor = Eio.Executor_pool.create ~sw:switch ~domain_count:workers domain_mgr in
          let t = {
            owner = Domain.self (); scope = outer; switch; executor; capacity = workers + max_waiting;
            admission; admitted = 0; open_ = true;
          } in
          Eio.Promise.resolve started t;
          Eio.Promise.await stopping;
          t.open_ <- false);
        let t = Eio.Promise.await ready in
        Eio.Fiber.check ();
        f t)

exception Abandoned

type failure = Before_fork | After_execute | Before_delivery | Before_failure_response

type reservation = Caller | Service | Service_with_permit | Released
type execution = Pending | Running | Complete | Revoked

let dispatch_to_pool _ executor work =
  Eio.Executor_pool.submit executor ~weight:1.0 work

let run_with_probe ?(dispatch=dispatch_to_pool) probe t fn ~dispose =
  match check t with
  | Error _ as error -> error
  | Ok () ->
    Eio.Fiber.check ();
    if t.admitted >= t.capacity then Error Error.Busy
    else
      let abandoned = Atomic.make false in
      let reservation = ref Caller in
      let execution = Atomic.make Pending in
      let response, respond = Eio.Promise.create () in
      let acknowledged, acknowledge = Eio.Promise.create () in
      (* The executor publishes only unit. Lazy.force retains the result before
         either executor boxing or service notification can allocate. Only the
         executor forces the cell until it publishes its completion. *)
      let result = lazy (fn ()) in
      let return_capacity () =
        let held_permit = !reservation = Service_with_permit in
        reservation := Released;
        t.admitted <- t.admitted - 1;
        match t.admission with
        | None -> ()
        | Some shared ->
          Atomic.decr shared.admitted;
          if held_permit then Atomic.incr shared.available
      in
      let release () =
        let held_permit = !reservation = Service_with_permit in
        return_capacity ();
        match t.admission with
        | Some shared when held_permit -> Admission.notify shared
        | None | Some _ -> ()
      in
      let release_delivered () =
        match t.admission with
        | Some shared when !reservation = Service_with_permit ->
          Admission.commit_delivery shared return_capacity
        | None | Some _ -> return_capacity ()
      in
      let finish () =
        if !reservation = Service || !reservation = Service_with_permit then
          match (if Lazy.is_val result then dispose (Lazy.force_val result)) with
          | () -> release ()
          | exception ex -> release (); raise ex
      in
      let await_acknowledgement () =
        match probe Before_delivery; Eio.Promise.resolve respond true with
        | () -> Eio.Promise.await acknowledged; true
        | exception Out_of_memory ->
          if Eio.Promise.is_resolved response then (Eio.Promise.await acknowledged; true)
          else false
      in
      let mark_complete () =
        ignore (Atomic.compare_and_set execution Running Complete)
      in
      let work () =
        match
          if Atomic.compare_and_set execution Pending Running then (
            if Atomic.get abandoned then raise Abandoned;
            ignore (Lazy.force result);
            probe After_execute)
        with
        | () -> mark_complete ()
        | exception ex -> mark_complete (); raise ex
      in
      let wait_for_completion () =
        while Atomic.get execution = Running do Eio.Fiber.yield () done
      in
      let rec drain () =
        (* Only a failed dispatch needs this fallback. No additional completion
           notification can be lost while registering a waiter or waking it. *)
        match Eio.Cancel.protect wait_for_completion with
        | () -> ()
        | exception Out_of_memory -> drain ()
      in
      let reject_dispatch () =
        let revoked = Atomic.compare_and_set execution Pending Revoked in
        if revoked || Atomic.get execution <> Running then (
          finish ();
          Eio.Promise.resolve respond false
        ) else (
          (* The worker won the race to start. Report failure to its caller
             while retaining the admission and result until the job exits. *)
          match probe Before_failure_response; Eio.Promise.resolve respond false with
          | () -> drain (); finish ()
          | exception _ ->
            drain ();
            finish ();
            if not (Eio.Promise.is_resolved response) then Eio.Promise.resolve respond false
        )
      in
      let deliver () =
        match await_acknowledgement () with
        | delivered ->
          finish ();
          if not delivered then Eio.Promise.resolve respond false
        | exception ex ->
          finish ();
          raise ex
      in
      let execute () =
        (* A failed fork can have queued its fiber before raising. It may
           execute only while the caller's reservation still exists. *)
        if !reservation = Caller then
          match
            reservation := Service;
            (match t.admission with
             | None -> ()
             | Some shared ->
               Admission.acquire shared (fun () -> reservation := Service_with_permit));
            dispatch t.switch t.executor work
          with
          | Ok () -> deliver ()
          | Error _ | exception _ -> reject_dispatch ()
      in
      let abort () =
        Atomic.set abandoned true;
        match !reservation with
        | Caller -> release ()
        | Service | Service_with_permit -> ignore (Eio.Promise.try_resolve acknowledge ())
        | Released -> ()
      in
      (* Allocate the complete handover and disposal state before either
         budget is charged. The shared permit follows that same ownership. *)
      if not (Option.fold ~none:true ~some:Admission.reserve t.admission) then Error Error.Busy
      else (
        t.admitted <- t.admitted + 1;
        match
          probe Before_fork;
          Eio.Fiber.fork ~sw:t.switch execute;
          let completed = Eio.Promise.await response in
          Eio.Fiber.check ();
          if completed then (
            let delivered = Ok (Lazy.force_val result) in
            Eio.Promise.resolve acknowledge ();
            delivered)
          else Error Error.Crypto_failure
        with
        | Ok _ as delivered -> release_delivered (); delivered
        | Error _ as error -> error
        | exception Out_of_memory -> abort (); Error Error.Crypto_failure
        | exception ex -> abort (); raise ex)

let run t fn ~dispose = run_with_probe ignore t fn ~dispose
