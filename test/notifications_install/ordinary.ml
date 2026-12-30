module N = Framework_notifications

let id = Option.get (N.id_of_string (String.make 43 'A'))
let request_id = Option.get (N.request_id_of_string (String.make 32 'a'))

let check_codecs () =
  assert (N.id_to_string id = String.make 43 'A');
  assert (N.id_of_string (String.make 43 'B') = None);
  assert (N.request_id_of_string (String.make 32 'A') = None)

let open_inbox inbox marker sender =
  let content = N.Summary_ready in
  assert (N.publish sender request_id content = Ok id);
  assert (N.publication sender request_id content = Ok (Some id));
  (match N.list inbox N.Unread_only ~before:None ~limit:1 with
   | Ok {items = [{id = listed; content = Summary_ready; state = Unread}]; next = None} ->
       assert (listed = id)
   | _ -> failwith "expected a single unread notice");
  assert (N.mark_read marker id = Ok ());
  match N.get inbox id with
  | Ok (Some {id = found; content = Summary_ready; state = Read}) -> assert (found = id)
  | _ -> failwith "expected the marked notice"

let check_closed inbox marker sender =
  assert (N.list inbox N.All ~before:None ~limit:1 = Error N.Closed);
  assert (N.mark_read marker id = Error N.Closed);
  assert (N.publish sender request_id N.Announcement_available = Error N.Closed)
