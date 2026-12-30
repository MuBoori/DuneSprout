(* The dispatcher classifier is total over plain, aggregate and finalizer
   wrapped exceptions. Shutdown and fatal runtime errors always propagate. *)
let cancelled = Eio.Cancel.Cancelled Exit
let member exn = exn, Eio.Exn.empty_backtrace
let multiple causes = Eio.Exn.Multiple (List.map member causes)

let () =
  let shutdown = [
    cancelled; Out_of_memory; Stack_overflow; Sys.Break;
    multiple [cancelled]; multiple [Failure "a"; cancelled]; multiple [Exit; Stack_overflow];
    multiple [Failure "a"; multiple [Exit; multiple [Out_of_memory]]];
    Fun.Finally_raised cancelled; Fun.Finally_raised (Fun.Finally_raised Sys.Break);
    Fun.Finally_raised (multiple [Exit; cancelled]);
    multiple [Fun.Finally_raised Stack_overflow];
    multiple [Exit; Fun.Finally_raised (multiple [Fun.Finally_raised cancelled])];
  ] and ordinary = [
    Failure "a"; Exit; Not_found; Invalid_argument "a"; End_of_file;
    multiple []; multiple [Failure "a"]; multiple [Exit; multiple [Not_found]];
    Fun.Finally_raised Exit; Fun.Finally_raised (multiple [Failure "a"]);
    multiple [Fun.Finally_raised (Fun.Finally_raised Exit)];
  ] in
  List.iteri (fun i exn ->
    if not (Queue_dispatch.is_shutdown exn) then failwith (Printf.sprintf "shutdown case %d contained" i)) shutdown;
  List.iteri (fun i exn ->
    if Queue_dispatch.is_shutdown exn then failwith (Printf.sprintf "ordinary case %d propagated" i)) ordinary
