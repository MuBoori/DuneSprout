module Eio = struct
  include Eio
  module Net = struct
    include Eio.Net
    let listen ?reuse_addr ?reuse_port ~backlog ~sw net addr =
      Atomic.incr Probe.binds;
      let socket = listen ?reuse_addr ?reuse_port ~backlog ~sw net addr in
      (match listening_addr socket with `Tcp (_, port) -> !Probe.after_bind port | `Unix _ -> ());
      socket
    let accept ~sw socket =
      !Probe.before_accept ();
      let accepted = accept ~sw socket in
      Domain.DLS.set Probe.pending_fork !Probe.next_fork;
      Atomic.incr Probe.accepted;
      accepted
  end
  module Fiber = struct
    include Eio.Fiber
    let fork ~sw child =
      match Domain.DLS.get Probe.pending_fork with
      | None -> fork ~sw child
      | Some fault ->
          Domain.DLS.set Probe.pending_fork None;
          (match fault with
           | Probe.Before_child -> ()
           | Probe.After_child -> fork ~sw child);
          failwith "injected connection fork failure"
  end
  module Semaphore = struct
    include Eio.Semaphore
    let acquire sem = acquire sem; !Probe.after_acquire ()
  end
end
