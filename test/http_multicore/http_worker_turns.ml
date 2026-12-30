(* Uninstalled test control. Install [await_turn] immediately before the real
   accept and register each factory's index before it hands over. Only the
   worker granted a turn may accept the next connection. *)
type t = Eio.Semaphore.t array
let index = Domain.DLS.new_key (fun () -> None)
let create count : t = Array.init count (fun _ -> Eio.Semaphore.make 0)
let register worker = Domain.DLS.set index (Some worker)
let await_turn turns () = Eio.Semaphore.acquire turns.(Option.get (Domain.DLS.get index))
let allow turns worker = Eio.Semaphore.release turns.(worker)
