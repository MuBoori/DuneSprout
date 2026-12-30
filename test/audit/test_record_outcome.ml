(* The outcome recorder re-raises every shutdown or fatal exception that the
   console classifier recognizes, including wrapped cancellation, after the
   fixed diagnostic; it returns after an ordinary append failure. *)
module R = Demo_cli.Audit_runtime
module A = Framework_audit

let event = A.Outcome {outcome = A.Succeeded; exit_status = 0}
let cancelled = Eio.Cancel.Cancelled (Failure "fixture")
let empty = Eio.Exn.empty_backtrace

let propagates name exn =
  match R.record_outcome (fun _ -> raise exn) event with
  | () -> Printf.printf "FAIL %s swallowed\n%!" name; false
  | exception raised when raised == exn -> Printf.printf "PASS %s re-raised\n%!" name; true
  | exception _ -> Printf.printf "FAIL %s replaced\n%!" name; false

let returns name exn =
  match R.record_outcome (fun _ -> raise exn) event with
  | () -> Printf.printf "PASS %s contained\n%!" name; true
  | exception _ -> Printf.printf "FAIL %s escaped\n%!" name; false

let () =
  let results = [
    propagates "break" Sys.Break;
    propagates "cancelled" cancelled;
    propagates "out_of_memory" Out_of_memory;
    propagates "stack_overflow" Stack_overflow;
    propagates "multiple" (Eio.Exn.Multiple [Failure "fixture", empty; cancelled, empty]);
    propagates "finally" (Fun.Finally_raised cancelled);
    propagates "finally_break" (Fun.Finally_raised Sys.Break);
    returns "failure" (Failure "fixture");
    returns "not_found" Not_found;
    returns "multiple_ordinary" (Eio.Exn.Multiple [Failure "fixture", empty; Not_found, empty]);
    (match R.record_outcome (fun _ -> Error ()) event with
     | () -> print_endline "PASS error contained"; true
     | exception _ -> print_endline "FAIL error escaped"; false);
  ] in
  if List.mem false results then exit 1
