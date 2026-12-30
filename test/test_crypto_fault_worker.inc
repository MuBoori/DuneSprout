
let fail_at failure =
  run_with_probe (fun stage -> if stage = failure then raise Out_of_memory)

let fail_before_dispatch worker fn ~dispose =
  run_with_probe ~dispatch:(fun _ _ _ -> raise Out_of_memory) ignore worker fn ~dispose

let fail_wait_registration ?(before_failure_response=ignore) await_worker_entry =
  let dispatch sw executor work =
    ignore (Eio.Executor_pool.submit_fork ~sw executor ~weight:1.0 work);
    await_worker_entry ();
    raise Out_of_memory
  in
  run_with_probe ~dispatch (function Before_failure_response -> before_failure_response () | _ -> ())

(* Observe exact balance in the test-only worker copy after fault injection;
   a local capacity check alone could mask an extra global release. *)
let idle_slots (admission : Admission.t) =
  Atomic.get admission.admitted, Atomic.get admission.available

let notify_for_test_teardown (admission : Admission.t) =
  Eio.Condition.broadcast admission.returned
