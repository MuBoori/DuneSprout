module N = Framework_notifications
module C = Notice_capability

let canonical = String.make 43 'A'
let opaque = Option.get (N.id_of_string canonical)
let key = Option.get (N.request_id_of_string (String.make 32 'e'))
let codecs () =
  assert (N.id_to_string opaque = canonical);
  List.iter (fun s -> assert (N.id_of_string s = None))
    [""; String.make 43 'B'; String.make 44 'A'; String.make 43 '='; String.make 43 '/'];
  List.iter (fun s -> assert (N.request_id_of_string s = None))
    [""; String.make 32 'A'; String.make 31 'f'; String.make 33 'a'];
  assert (C.decode (C.encode N.Summary_ready) = Some N.Summary_ready);
  assert (C.decode "untrusted" = None)

let authority () = Eio_main.run @@ fun _ ->
  let calls = ref 0 in
  let get _ = incr calls; Ok None in
  let page _ ~before:_ ~limit:_ = incr calls; Ok C.{items=[]; next=None} in
  let escaped = C.with_inbox ~get ~list:page (fun inbox ->
    assert (N.list inbox N.All ~before:None ~limit:0 = Error N.Invalid_input);
    assert (N.list inbox N.All ~before:None ~limit:17 = Error N.Invalid_input);
    assert (N.get inbox opaque = Ok None);
    Eio.Switch.run (fun sw ->
      let child = Eio.Fiber.fork_promise ~sw (fun () -> N.get inbox opaque) in
      assert (Eio.Promise.await_exn child = Error N.Closed));
    assert (Domain.join (Domain.spawn (fun () -> N.get inbox opaque)) = Error N.Closed);
    inbox) in
  assert (N.get escaped opaque = Error N.Closed && !calls = 1);
  let holder = ref None in
  (match C.with_marker ~mark_read:(fun _ -> incr calls; Ok ()) (fun marker ->
    holder := Some marker; raise Exit) with exception Exit -> () | _ -> assert false);
  assert (N.mark_read (Option.get !holder) opaque = Error N.Closed);
  let sender = C.with_sender ~publish:(fun _ _ -> Ok opaque)
      ~publication:(fun _ _ -> Ok (Some opaque)) (fun sender ->
        assert (N.publish sender key N.Summary_ready = Ok opaque);
        assert (N.publication sender key N.Summary_ready = Ok (Some opaque)); sender) in
  assert (N.publish sender key N.Announcement_available = Error N.Closed)

let () = Alcotest.run "notification contract" ["recipient", [
  "canonical IDs and content", `Quick, codecs;
  "revocable fiber-bound capabilities", `Quick, authority]]
