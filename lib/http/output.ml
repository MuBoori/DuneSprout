type t = {
  domain : Domain.id;
  write : claim:(unit -> unit) -> Reply.wire -> unit;
  mutable started : bool;
}
exception Already_started

let create ~write = { domain = Domain.self (); write; started = false }

let check_owner output =
  if Domain.self () <> output.domain then invalid_arg "output accessed from wrong domain"

let started output = check_owner output; output.started

let send output ~authorize wire =
  let check_unused () = if started output then raise Already_started in
  check_unused ();
  let available = ref true in
  let claim () =
    check_unused ();
    if not !available then raise Already_started;
    available := false;
    (* The reviewed authorization and the first enqueue on return do not yield. *)
    authorize ();
    output.started <- true in
  Fun.protect (fun () -> output.write ~claim wire) ~finally:(fun () -> available := false)
