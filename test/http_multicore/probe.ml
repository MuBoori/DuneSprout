(* Installed bootstrap has no observation or injection callbacks. *)
let before_accept = ref (fun () -> ())
let accepted = Atomic.make 0
let binds = Atomic.make 0
let after_bind : (int -> unit) ref = ref ignore
type fork_fault = Before_child | After_child
let next_fork : fork_fault option ref = ref None
let pending_fork : fork_fault option Domain.DLS.key = Domain.DLS.new_key (fun () -> None)
let after_acquire = ref (fun () -> ())
