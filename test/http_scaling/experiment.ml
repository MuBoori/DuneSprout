let accepted = Domain.DLS.new_key (fun () -> false)
let connections = Atomic.make 0
let active = Atomic.make 0
let peak = Atomic.make 0
let domain_lock = Mutex.create ()
let domains : Domain.id list ref = ref []
let observed = Domain.DLS.new_key (fun () -> false)

let rec maximum value =
  let previous = Atomic.get peak in
  if value > previous && not (Atomic.compare_and_set peak previous value) then maximum value

let connection fn =
  if not (Domain.DLS.get observed) then (
    Mutex.protect domain_lock (fun () -> domains := Domain.self () :: !domains);
    Domain.DLS.set observed true);
  ignore (Atomic.fetch_and_add connections 1);
  maximum (Atomic.fetch_and_add active 1 + 1);
  Fun.protect fn ~finally:(fun () -> ignore (Atomic.fetch_and_add active (-1)))

let domain_count () = Mutex.protect domain_lock (fun () -> List.length !domains)
