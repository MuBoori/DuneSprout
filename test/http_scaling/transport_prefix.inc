(* Count accepted flows until close completes. The worker releases its slot
   after close, so another domain can accept before the old fiber returns. *)
module Eio = struct
  include Eio
  module Net = struct
    include Eio.Net
    let accept ~sw socket =
      let connection = accept ~sw socket in
      Experiment.accepted ();
      connection
  end
  module Flow = struct
    include Eio.Flow
    let close flow = Fun.protect (fun () -> close flow) ~finally:Experiment.closed
  end
end
