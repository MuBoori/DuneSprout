(* Mark only the child fork following a successful accept on this domain. *)
module Eio = struct
  include Eio
  module Net = struct
    include Eio.Net
    let accept ~sw socket =
      let connection = accept ~sw socket in
      Domain.DLS.set Experiment.accepted true;
      connection
  end
  module Fiber = struct
    include Eio.Fiber
    let fork ~sw child =
      if Domain.DLS.get Experiment.accepted then (
        Domain.DLS.set Experiment.accepted false;
        fork ~sw (fun () -> Experiment.connection child))
      else fork ~sw child
  end
end
