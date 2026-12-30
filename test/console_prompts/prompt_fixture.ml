module C = Framework_console
module P = C.Prompt
module G = C.Progress
module R = Framework_console_eio
let get = function Ok value -> value | Error _ -> failwith "invalid fixture declaration"
let ( let* ) = Result.bind

let reply code message = get (C.failure ~status:2 ~code ~message)

let prompt_error = function
  | P.Disabled -> reply "interaction_disabled" "Interaction is disabled"
  | P.Unavailable -> reply "terminal_unavailable" "Matching terminal required"
  | P.End_of_input -> reply "end_of_input" "Input ended"
  | P.Invalid_answer -> reply "invalid_answer" "Invalid answer"
  | P.Limit -> reply "prompt_limit" "Prompt limit exceeded"
  | P.Closed | P.Output_failed | P.Input_failed ->
      get (C.failure ~status:5 ~code:"prompt_failed" ~message:"Prompt failed")

let progress_error _ = get (C.failure ~status:5 ~code:"progress_failed" ~message:"Progress failed")

let confirmation = get (P.label "Proceed with preview?")
let menu = get (P.label "Select a preview")
let choices = get (P.choices [get (P.label "Summary"), `Summary; get (P.label "Details"), `Details])
let progress_label = get (P.label "Preparing preview")

let ask context =
  let* yes = Result.map_error prompt_error (P.confirm context confirmation) in
  if not yes then Error (reply "declined" "Preview declined")
  else Result.map_error prompt_error (P.select context menu choices)

let handler context ~interactive ~progress_only =
  if progress_only then Ok `Summary
  else if not interactive then ask context
  else Eio_main.run @@ fun env ->
  let grace = get (R.grace ~seconds:0.1) in
  match R.run ~clock:(Eio.Stdenv.mono_clock env) ~grace (fun ~sw:_ ~stop:_ -> ask context) with
  | Ok result -> result
  | Error (R.Interrupted R.Interrupt) -> Error (C.interrupted `Interrupt)
  | Error (R.Interrupted R.Terminate) -> Error (C.interrupted `Terminate)
  | Error (R.Busy | R.Failed) -> Error (get (C.failure ~status:5 ~code:"prompt_failed" ~message:"Prompt failed"))

let term =
  let open Cmdliner in
  let interactive = Arg.(value & flag & info ["interactive"]) in
  let noninteractive = Arg.(value & flag & info ["no-interaction"]) in
  let only_progress = Arg.(value & flag & info ["progress-only"]) in
  let json = Arg.(value & flag & info ["json"]) in
  let parse yes no progress json =
    if yes && no then `Error (false,"Choose one interaction mode")
    else `Ok (yes,progress,json) in
  let args = Term.(ret (const parse $ interactive $ noninteractive $ only_progress $ json)) in
  let stream channel message = output_string channel message; flush channel; Ok () in
  let terminal = Framework_console_terminal.attach
    (C.streams ~stdout:(stream stdout) ~stderr:(stream stderr) ()) in
  C.deferred_term ~propagate:R.is_shutdown ~command:(get (C.command_name "fixture:prompt"))
    ~terminal ~hooks:C.no_scope ~mode:(fun (_,_,json) -> if json then C.Json else C.Text)
    ~interaction:(fun (interactive,_,_) -> if interactive then C.Interactive else C.Noninteractive)
    ~input:(fun _ -> C.No_input) args (fun context (interactive,progress_only,_) () ->
      let* selection = handler context ~interactive ~progress_only in
      let mark result = Result.map_error progress_error result in
      let* progress = mark (G.start context progress_label ~total:2) in
      let* () = mark (G.update progress 0) in
      let* () = mark (G.update progress 2) in
      let selected = match selection with `Summary -> "summary" | `Details -> "details" in
      Ok (C.success ~text:selected (`Assoc ["selected",`String selected])))
