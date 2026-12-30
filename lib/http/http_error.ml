type representation = Plain | Html | Json | Problem_json

(* Concurrent fibers and finalizers can wrap the original fatal failure. *)
let rec fatal_cause ?(include_break=false) ((ex, bt) as cause) =
  match ex with
  | Out_of_memory | Stack_overflow -> Some cause
  | Sys.Break when include_break -> Some cause
  | Eio.Exn.Multiple causes -> List.find_map (fatal_cause ~include_break) causes
  | Fun.Finally_raised error -> fatal_cause ~include_break (error, bt)
  | _ -> None

let raise_fatal cause =
  Option.iter (fun (ex, bt) -> Printexc.raise_with_backtrace ex bt) (fatal_cause cause)

let propagate error =
  let bt = Printexc.get_raw_backtrace () in
  match error with
  | Eio.Cancel.Cancelled _ -> Printexc.raise_with_backtrace error bt
  | _ -> raise_fatal (error, bt)
