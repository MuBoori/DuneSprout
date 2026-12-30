type signal = Interrupt | Terminate
type error = Busy | Interrupted of signal | Failed

type grace = float
let grace ~seconds =
  if Float.is_finite seconds && seconds >= 0. && seconds <= 5. then Ok seconds
  else Error `Invalid_grace

let rec is_shutdown = function
  | Sys.Break | Out_of_memory | Stack_overflow | Eio.Cancel.Cancelled _ -> true
  | Fun.Finally_raised cause -> is_shutdown cause
  | Eio.Exn.Multiple causes -> List.exists (fun (cause, _) -> is_shutdown cause) causes
  | _ -> false

let active = Atomic.make false

let with_signals f =
  if not (Atomic.compare_and_set active false true) then Error Busy
  else Fun.protect ~finally:(fun () -> Atomic.set active false) (fun () ->
    let stop, resolve = Eio.Promise.create () in
    let handler signal = Sys.Signal_handle (fun _ ->
      ignore (Eio.Promise.try_resolve resolve signal)) in
    let interrupt = Sys.signal Sys.sigint (handler Interrupt) in
    Fun.protect ~finally:(fun () -> Sys.set_signal Sys.sigint interrupt) (fun () ->
      let terminate = Sys.signal Sys.sigterm (handler Terminate) in
      Fun.protect ~finally:(fun () -> Sys.set_signal Sys.sigterm terminate) (fun () -> f stop)))

let run ~clock ~grace f =
  try
    Eio.Fiber.check ();
    with_signals (fun stop ->
      let result =
        Eio.Fiber.first
          (fun () -> Some (Eio.Switch.run (fun sw -> f ~sw ~stop)))
          (fun () -> ignore (Eio.Promise.await stop); Eio.Time.Mono.sleep clock grace; None) in
      Eio.Fiber.check ();
      match Eio.Promise.peek stop, result with
      | Some signal, _ -> Error (Interrupted signal)
      | None, Some value -> Ok value
      | None, None -> assert false)
  with exn when not (is_shutdown exn) -> Error Failed
