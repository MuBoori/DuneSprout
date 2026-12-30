let with_fake ~capacity event f =
  if capacity < 1 || capacity > 256 then Error `Invalid_capacity else
  let mutex = Mutex.create () and encoder = Atomic.make (Some (Event_bootstrap.encode event)) in
  let recorded = ref [] and count = ref 0 in
  let publish value =
    match Atomic.get encoder with
    | None -> Error Framework_events.Closed
    | Some encode ->
        let code = encode value in
        Mutex.protect mutex (fun () ->
          if Option.is_none (Atomic.get encoder) then Error Framework_events.Closed
          else match code with
            | None -> Error Framework_events.Invalid_payload
            | Some _ when !count >= capacity -> Error Framework_events.Full
            | Some code -> recorded := code :: !recorded; incr count; Ok []) in
  let snapshot = ref [] in
  let close () = Mutex.protect mutex (fun () ->
    Atomic.set encoder None;
    snapshot := !recorded;
    recorded := []) in
  let result = Fun.protect ~finally:close (fun () -> f (Event_capability.issue publish)) in
  Ok (result,List.rev !snapshot)
