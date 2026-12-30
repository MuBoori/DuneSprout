module L = Framework_http_bootstrap.Lifecycle

let ( let* ) = L.bind
let assert_trace events expected = assert (List.rev !events = expected)

let resource events name value =
  L.resource ~name
    ~acquire:(fun ~sw:_ -> events := ("boot " ^ name) :: !events; Ok value)
    ~release:(fun _ -> events := ("release " ^ name) :: !events)

let () = Eio_main.run @@ fun _ ->
  let events = ref [] in
  let plan =
    let* number = resource events "number" 17 in
    resource events "label" (string_of_int number) in
  assert (!events = []);
  assert (L.run plan (fun label -> events := ("use " ^ label) :: !events; label) = Ok "17");
  assert_trace events ["boot number";"boot label";"use 17";"release label";"release number"];
  events := [];
  let failed =
    let* _ = resource events "first" () in
    let* _ = resource events "second" () in
    L.resource ~name:"refused" ~acquire:(fun ~sw:_ -> events := "refused" :: !events; Error ())
      ~release:(fun () -> assert false) in
  assert (L.run failed (fun _ -> assert false) = Error (L.Unavailable_provider "refused"));
  assert_trace events ["boot first";"boot second";"refused";"release second";"release first"];
  events := [];
  let duplicate =
    let* _ = resource events "one" () in
    resource events "one" () in
  assert (L.run duplicate (fun _ -> assert false) = Error (L.Duplicate_provider "one"));
  assert_trace events ["boot one";"release one"];
  events := [];
  let cleanup_failure =
    let* () = resource events "ok" () in
    L.resource ~name:"bad-cleanup" ~acquire:(fun ~sw:_ -> Ok ())
      ~release:(fun () -> events := "failed release" :: !events; failwith "sensitive diagnostic") in
  assert (L.run cleanup_failure (fun () -> ()) = Error (L.Cleanup_failed "bad-cleanup"));
  assert_trace events ["boot ok";"failed release";"release ok"];
  events := [];
  let refused_with_failed_cleanup =
    let* () = cleanup_failure in
    L.resource ~name:"refused" ~acquire:(fun ~sw:_ -> events := "refused" :: !events; Error ())
      ~release:(fun _ -> assert false) in
  assert (L.run refused_with_failed_cleanup (fun _ -> assert false) =
    Error (L.Unavailable_provider "refused"));
  assert_trace events ["boot ok";"refused";"failed release";"release ok"];
  events := [];
  let worker () =
    let started, mark_started = Eio.Promise.create () in
    L.resource ~name:"worker"
      ~acquire:(fun ~sw ->
        Eio.Fiber.fork ~sw (fun () ->
          Fun.protect (fun () ->
            events := "started" :: !events;
            Eio.Promise.resolve mark_started ();
            Eio.Fiber.await_cancel ())
            ~finally:(fun () -> events := "cancelled" :: !events));
        Eio.Promise.await started; Ok ())
      ~release:(fun () -> events := "released" :: !events) in
  let rejected =
    let* () = worker () in
    L.resource ~name:"next" ~acquire:(fun ~sw:_ -> Error ()) ~release:(fun () -> assert false) in
  assert (L.run rejected (fun _ -> assert false) = Error (L.Unavailable_provider "next"));
  assert_trace events ["started";"cancelled";"released"];
  events := [];
  let in_use, reached = Eio.Promise.create () in
  Eio.Fiber.first
    (fun () ->
      ignore (L.run (worker ()) (fun () ->
        Eio.Promise.resolve reached ();
        Eio.Fiber.await_cancel ())))
    (fun () -> Eio.Promise.await in_use);
  assert_trace events ["started";"cancelled";"released"]
