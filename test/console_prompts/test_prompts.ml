module C = Framework_console
module P = C.Prompt
module G = C.Progress
let get = function Ok value -> value | Error _ -> failwith "invalid fixture"
let command = get (C.command_name "prompt-test")
let label = get (P.label "Choose")
let run ?(interaction=C.Noninteractive) ?(input=C.No_input) terminal f =
  let term = C.term ~command ~terminal ~interaction:(fun () -> interaction) ~hooks:C.no_scope
      ~mode:(fun () -> C.Json) ~input:(fun () -> input) (Cmdliner.Term.const ())
      (fun context () () -> f context; Ok (C.success ~text:"ok" (`String "ok"))) in
  let cmd = Cmdliner.Cmd.v (Cmdliner.Cmd.info "prompt-test") term in
  Cmdliner.Cmd.eval' ~catch:false ~argv:[|"prompt-test"|] cmd

let () =
  assert (Result.is_error (P.label "escape\027[1m"));
  assert (Result.is_error (P.label "multi\nline"));
  let text = get (P.label "A label") and other = get (P.label "Another label") in
  assert (Result.is_error (P.choices []));
  assert (Result.is_error (P.choices [text,1;text,2]));
  let choices = get (P.choices [text,`One;other,`Two]) in
  let stderr = Buffer.create 128 in
  let terminal = C.streams ~read:(fun _ -> assert false) ~stdout:(fun _ -> Ok ())
      ~stderr:(fun s -> Buffer.add_string stderr s; Ok ()) () in
  let terminal = C.Prompt_adapter.attach ~ask:(fun ~emit:_ ~limit:_ -> assert false) terminal in
  assert (run terminal (fun context ->
    assert (P.confirm context label = Error P.Disabled);
    assert (P.select context label choices = Error P.Disabled)) = 0);
  assert (Buffer.length stderr = 0);
  let input = C.Read_at_most (get (C.input_limit 16)) in
  assert (run ~input terminal (fun _ -> assert false) = 2);
  assert (run ~interaction:C.Interactive ~input terminal (fun _ -> assert false) = 2);
  let replies = ref [Ok "yes"; Ok "2"; Ok "01"] in
  let terminal = C.Prompt_adapter.attach terminal ~ask:(fun ~emit ~limit ->
    assert (limit = 64 && emit ());
    match !replies with
    | value :: rest -> replies := rest; value
    | [] -> assert false) in
  assert (run ~interaction:C.Interactive terminal (fun context ->
    assert (P.confirm context label = Ok true);
    assert (P.select context label choices = Ok `Two);
    assert (P.select context label choices = Error P.Invalid_answer);
    assert (P.confirm context label = Error P.Closed)) = 0);
  assert (!replies = []);
  let calls = ref 0 in
  let terminal = C.Prompt_adapter.attach terminal ~ask:(fun ~emit ~limit:_ ->
    incr calls;
    assert (emit ());
    assert (not (emit ()));
    Ok "no") in
  assert (run ~interaction:C.Interactive terminal (fun context ->
    for _ = 1 to 4 do assert (P.confirm context label = Ok false) done;
    assert (P.confirm context label = Error P.Limit)) = 0);
  assert (!calls = 4);
  let terminal = C.Prompt_adapter.attach terminal ~ask:(fun ~emit:_ ~limit:_ -> Ok "yes") in
  assert (run ~interaction:C.Interactive terminal (fun context ->
    assert (P.confirm context label = Error P.Input_failed)) = 0);
  let held = ref None in
  assert (run terminal (fun context ->
    let progress = get (G.start context text ~total:65) in
    held := Some progress;
    assert (G.update progress 0 = Ok ());
    assert (G.update progress 0 = Error G.Invalid_progress);
    for step = 1 to 63 do assert (G.update progress step = Ok ()) done;
    assert (G.update progress 64 = Error G.Limit)) = 0);
  assert (G.update (Option.get !held) 65 = Error G.Closed)
