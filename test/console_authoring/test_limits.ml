module C = Framework_console

let get = function Ok value -> value | Error _ -> failwith "invalid test definition"
let command = get (C.command_name "test")
let limit = get (C.input_limit 4)
let success = Ok (C.success ~text:"ok" `Null)
let error = get (C.failure ~status:6 ~code:"test_failed" ~message:"Test failed")

let evaluate ?propagate hooks ?(input=C.No_input) ?(mode=C.Text) streams handle =
  let term = C.term ?propagate ~command ~terminal:streams ~hooks ~mode:(fun () -> mode) ~input:(fun () -> input)
      (Cmdliner.Term.const ()) (fun ctx () resource -> handle ctx resource) in
  let command = Cmdliner.Cmd.v (Cmdliner.Cmd.info "test") term in
  Cmdliner.Cmd.eval' ~catch:false ~argv:[|"test"|] command

let () =
  let output = Buffer.create 128 and diagnostics = Buffer.create 128 in
  let write buffer chunk = Buffer.add_string buffer chunk; Ok () in
  let streams ?read () = C.streams ?read ~stdout:(write output) ~stderr:(write diagnostics) () in
  let run_with hooks ?propagate ?input ?mode terminal handle =
    Buffer.clear output; Buffer.clear diagnostics;
    let code = evaluate ?propagate hooks ?input ?mode terminal handle in
    code, Buffer.contents output, Buffer.contents diagnostics in
  let run = run_with C.no_scope in
  let missing = run ~input:(C.Read_at_most limit) (streams ()) (fun _ _ -> assert false) in
  assert (missing = (2, "", "Input is unavailable\n"));
  let oversized requested = Ok (String.make (requested + 1) 'a') in
  assert (run ~input:(C.Read_at_most limit) (streams ~read:oversized ()) (fun _ _ -> assert false)
    = (5, "", "Input could not be read\n"));
  let calls = ref [] in
  let never_read _ = assert false in
  let hooks = C.both
    (C.scope ~acquire:(fun _ -> calls := "outer" :: !calls; Ok ())
      ~release:(fun _ () -> calls := "release" :: !calls))
    (C.scope ~acquire:(fun _ -> calls := "inner" :: !calls; Error error)
      ~release:(fun _ () -> assert false)) in
  assert (run_with hooks (streams ~read:never_read ()) (fun _ _ -> assert false)
    = (6, "", "Test failed\n"));
  assert (List.rev !calls = ["outer";"inner";"release"]);
  let retained = ref None in
  let released = ref false in
  let hooks = C.scope ~acquire:(fun _ -> Ok ()) ~release:(fun _ () -> released := true) in
  (match run_with hooks ~propagate:(function Exit -> true | _ -> false) (streams ())
     (fun context () -> retained := Some context; raise Exit) with
   | exception Exit -> ()
   | _ -> assert false);
  assert !released;
  C.diagnostic (Option.get !retained) "late";
  assert (Buffer.length diagnostics = 0);
  let chunks = ref ["ab"; "cd"; ""] and requested = ref [] in
  let read max =
    requested := max :: !requested;
    match !chunks with
    | chunk :: rest -> chunks := rest; Ok chunk
    | [] -> assert false in
  let check context () =
    assert (C.input context = Some "abcd");
    Domain.join (Domain.spawn (fun () ->
      assert (C.input context = None);
      C.diagnostic context "foreign"));
    retained := Some context;
    success in
  assert (run ~input:(C.Read_at_most limit) (streams ~read ()) check = (0, "ok\n", ""));
  assert (List.rev !requested = [5;3;1] && !chunks = []);
  assert (C.input (Option.get !retained) = None);
  let at_limit = String.make 16_384 'd' in
  assert (run (streams ()) (fun context () -> C.diagnostic context at_limit; success)
    = (0,"ok\n",at_limit));
  assert (run (streams ()) (fun context () ->
    C.diagnostic context at_limit; C.diagnostic context "!"; success) = (5,"",at_limit));
  let big = String.make 65_535 'o' in
  assert (run (streams ()) (fun _ () -> Ok (C.success ~text:big `Null)) = (0,big ^ "\n",""));
  assert (run ~mode:C.Json (streams ()) (fun _ () -> Ok (C.success ~text:"ignored" (`String big)))
    = (5,"",""));
  assert (run ~mode:C.Json (streams ()) (fun _ () ->
    Ok (C.success ~text:"ignored" (`Assoc ["nested", `Assoc ["key", `Null; "key", `Int 1]])))
    = (5,"",""));
  let raw_failure () = failwith "PRIVATE-INJECTED-EXCEPTION" in
  assert (run ~input:(C.Read_at_most limit) (streams ~read:(fun _ -> raw_failure ()) ())
    (fun _ _ -> assert false) = (5,"","Input could not be read\n"));
  let acquired = C.scope ~acquire:(fun _ -> raw_failure ()) ~release:(fun _ () -> assert false) in
  assert (run_with acquired (streams ()) (fun _ _ -> assert false) = (5,"","Command failed\n"));
  let stop = Fun.Finally_raised Out_of_memory in
  let release_fails = C.scope ~acquire:(fun _ -> Ok ()) ~release:(fun _ () -> raw_failure ()) in
  (match run_with release_fails (streams ()) (fun _ _ -> raise stop) with
   | exception reported when reported == stop -> ()
   | _ -> assert false);
  let throwing = C.streams ~stdout:(fun _ -> raw_failure ()) ~stderr:(fun _ -> raw_failure ()) () in
  assert (run throwing (fun _ _ -> success) = (5,"",""));
  assert (run throwing (fun context () -> C.diagnostic context "notice"; success) = (5,"",""));
  let sink_failure = C.streams ~stdout:(fun _ -> Error ()) ~stderr:(write diagnostics) () in
  assert (run sink_failure (fun _ () -> success) = (5,"",""));
  let quiet = C.streams ~stdout:(write output) ~stderr:(fun _ -> Error ()) () in
  assert (run quiet (fun context () -> C.diagnostic context "failed"; success) = (5,"",""));
  assert (Result.is_error (C.input_limit 65_537));
  assert (Result.is_error (C.failure ~status:124 ~code:"invalid" ~message:"reserved"));
  assert (Result.is_error (C.failure ~status:6 ~code:"invalid_1" ~message:"schema forbids digits"))
