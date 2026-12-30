(* The example of docs/test-clients.md with a real program: the same application function
   on the real runner. test_guide.py writes the operator's program file, which names
   fixture_thumbnail.exe, and gives the settings. *)
let thumbnail = Declared.thumbnail and registry = Declared.registry

let test_real_program env =
  let settings = Result.get_ok (Framework_process_startup.settings_of_environment ~read:Sys.getenv_opt) in
  Framework_process_bootstrap.with_runner env settings registry (fun runner _ ->
    assert (Thumbnail.make runner thumbnail "one" = Ok "--width=640 --strip one"))

let () =
  Eio_main.run @@ fun env ->
  test_real_program env;
  print_endline "guide: 1 example with a real program ran"
