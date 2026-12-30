module C = Notice_capability

let () = Eio_main.run @@ fun _ ->
  let state = ref C.Unread in
  let item () = C.{id = Ordinary.id; content = Summary_ready; state = !state} in
  let get id = assert (id = Ordinary.id); Ok (Some (item ())) in
  let list filter ~before ~limit =
    assert (filter = C.Unread_only && before = None && limit = 1);
    Ok C.{items = [item ()]; next = None}
  in
  let mark_read id = assert (id = Ordinary.id); state := C.Read; Ok () in
  let publish key content =
    assert (key = Ordinary.request_id && content = C.Summary_ready); Ok Ordinary.id
  in
  let publication key content = Result.map Option.some (publish key content) in
  let inbox, marker, sender =
    C.with_inbox ~get ~list @@ fun inbox ->
    C.with_marker ~mark_read @@ fun marker ->
    C.with_sender ~publish ~publication @@ fun sender ->
    Ordinary.open_inbox inbox marker sender;
    inbox, marker, sender
  in
  Ordinary.check_closed inbox marker sender
