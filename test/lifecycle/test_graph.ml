module L = Framework_http_bootstrap.Lifecycle
module G = L.Graph

let ok = function Ok value -> value | Error _ -> assert false
exception Mapper_failed

let constant_binding key value =
  G.binding key ~needs:(G.constant value) ~acquire:(fun value ~sw:_ -> Ok value)
    ~release:ignore

let rejects_recipe make =
  match make () with
  | _ -> assert false
  | exception Invalid_argument message -> assert (message = "provider dependency recipe exceeds its limit")
  | exception _ -> assert false

let declarations () =
  (match G.key "Secret material" with
   | _ -> assert false
   | exception Invalid_argument message -> assert (message = "invalid provider name"));
  let a : int G.key = G.key "a" in
  let b : string G.key = G.key "b" in
  let c : unit G.key = G.key "c" in
  let missing : string G.key = G.key "missing" in
  let foreign : int G.key = G.key "a" in
  let a_value = constant_binding a 7 in
  let b_value = constant_binding b "value" in
  let unused_missing = G.binding c ~needs:(G.require missing)
    ~acquire:(fun _ ~sw:_ -> assert false) ~release:ignore in
  assert (G.compile [b_value;a_value;b_value;a_value] (G.constant ()) =
    Error (G.Duplicate_binding "a"));
  assert (G.compile [a_value;b_value;a_value;b_value] (G.constant ()) =
    Error (G.Duplicate_binding "a"));
  assert (G.compile [unused_missing;a_value] (G.require foreign) =
    Error (G.Missing_dependency {provider=Some "c";dependency="missing"}));
  assert (G.compile [a_value] (G.require foreign) =
    Error (G.Missing_dependency {provider=None;dependency="a"}));
  let cycle_a left right = G.binding a ~needs:(G.map2 (fun _ _ -> ()) left right)
    ~acquire:(fun () ~sw:_ -> assert false) ~release:ignore in
  let cycle_b = G.binding b ~needs:(G.require a)
    ~acquire:(fun _ ~sw:_ -> assert false) ~release:ignore in
  let cycle_c = G.binding c ~needs:(G.require c)
    ~acquire:(fun () ~sw:_ -> assert false) ~release:ignore in
  assert (G.compile [cycle_c;cycle_a (G.require c) (G.require b);cycle_b] (G.constant ()) =
    Error (G.Dependency_cycle ["a";"b";"a"]));
  assert (G.compile [cycle_b;cycle_a (G.require b) (G.require c);cycle_c] (G.require c) =
    Error (G.Dependency_cycle ["a";"b";"a"]));
  assert (G.compile [cycle_b;cycle_a (G.require b) (G.require c);cycle_c] (G.require missing) =
    Error (G.Missing_dependency {provider=None;dependency="missing"}));
  assert (G.compile [cycle_c] (G.constant ()) = Error (G.Dependency_cycle ["c";"c"]));
  let bounded = List.init 64 (fun i -> constant_binding (G.key ("p" ^ string_of_int i)) ()) in
  ignore (ok (G.compile bounded (G.constant ())));
  assert (G.compile (a_value :: bounded) (G.constant ()) = Error G.Too_many_bindings);
  let rec recipe n initial need =
    if n = 0 then initial else recipe (n - 1) (G.map2 (fun _ _ -> ()) initial need) need in
  ignore (ok (G.compile [a_value] (recipe 64 (G.constant ()) (G.require a))));
  rejects_recipe (fun () -> recipe 65 (G.constant ()) (G.require a));
  ignore (ok (G.compile [] (recipe 127 (G.constant ()) (G.constant ()))));
  rejects_recipe (fun () -> recipe 128 (G.constant ()) (G.constant ()))

let execution () =
  let source : int G.key = G.key "source" in
  let label : string G.key = G.key "label" in
  let unused : unit G.key = G.key "unused" in
  let events = ref [] in
  let note event = events := event :: !events in
  let assert_events expected =
    assert (List.rev !events = expected);
    events := [] in
  let source_binding value = G.binding source ~needs:(G.constant ())
    ~acquire:(fun () ~sw:_ -> note "acquire source"; Ok value)
    ~release:(fun _ -> note "release source") in
  let label_input = G.map2 (fun n () -> note "read label dependencies"; n)
    (G.require source) (G.constant ()) in
  let label_binding = G.binding label ~needs:label_input
    ~acquire:(fun n ~sw:_ -> note "acquire label"; Ok (string_of_int n))
    ~release:(fun _ -> note "release label") in
  let unused_binding = G.binding unused ~needs:(G.require source)
    ~acquire:(fun _ ~sw:_ -> assert false) ~release:ignore in
  let target = G.map2 (fun label n -> note "read roots"; label,n)
    (G.require label) (G.require source) in
  let plan = ok (G.compile [unused_binding;label_binding;source_binding 17] target) in
  assert_events [];
  let exercise plan expected =
    assert (L.run plan (fun pair -> note "use"; pair) = Ok expected);
    assert_events ["acquire source";"read label dependencies";"acquire label";"read roots";"use";
      "release label";"release source"] in
  exercise plan ("17",17);
  exercise plan ("17",17);
  exercise (ok (G.compile [source_binding 19;label_binding] target)) ("19",19);
  let refused = G.binding label ~needs:(G.require source)
    ~acquire:(fun _ ~sw:_ -> note "refuse label"; Error ()) ~release:(fun _ -> assert false) in
  let failed = ok (G.compile [refused;source_binding 17] target) in
  assert_events [];
  assert (L.run failed (fun _ -> assert false) = Error (L.Unavailable_provider "label"));
  assert_events ["acquire source";"refuse label";"release source"];
  let raising = G.map2 (fun _ () -> note "mapper raised"; raise Mapper_failed)
    (G.require label) (G.constant ()) in
  let fails_in_mapper = ok (G.compile [label_binding;source_binding 17] raising) in
  assert_events [];
  (match L.run fails_in_mapper (fun _ -> assert false) with
   | _ -> assert false
   | exception Mapper_failed -> ());
  assert_events ["acquire source";"read label dependencies";"acquire label";"mapper raised";
    "release label";"release source"];
  let reading, mark_reading = Eio.Promise.create () in
  let waiting = G.map2 (fun _ () ->
    note "mapper waiting";
    Eio.Promise.resolve mark_reading ();
    Eio.Fiber.await_cancel ()) (G.require source) (G.constant ()) in
  let blocked = G.binding label ~needs:waiting
    ~acquire:(fun () ~sw:_ -> assert false) ~release:(fun _ -> assert false) in
  let cancels_in_mapper = ok (G.compile [blocked;source_binding 17] (G.require label)) in
  Eio.Fiber.first
    (fun () -> ignore (L.run cancels_in_mapper (fun _ -> assert false)))
    (fun () -> Eio.Promise.await reading);
  assert_events ["acquire source";"mapper waiting";"release source"]

let () =
  declarations ();
  Eio_main.run (fun _ -> execution ())
