(* The example of docs/test-clients.md for program runs. test_guide.py finds it here,
   word for word; what is around it makes it run. *)
let thumbnail = Declared.thumbnail and registry = Declared.registry

module Fake = Framework_process_fake

let test_thumbnail env =
  let outcomes, runs = Result.get_ok
    (Fake.with_runner env registry
       [ Fake.finish ~stdout:"small" ~status:0 thumbnail;
         Fake.fail (Fake.Silent_after "sm") thumbnail;
         Fake.fail (Fake.Killed_by 9) thumbnail ]
       (fun runner -> List.map (Thumbnail.make runner thumbnail) ["one"; "two"; "three"])) in
  assert (outcomes = [Ok "small"; Error `Try_later; Error `Failed]);
  assert (List.map Fake.input runs = ["one"; "two"; "three"]);
  assert (Fake.arguments (List.hd runs) = ["--width=640"; "--strip"])

let () =
  Eio_main.run @@ fun env ->
  test_thumbnail env;
  print_endline "guide: 1 example of program runs ran"
