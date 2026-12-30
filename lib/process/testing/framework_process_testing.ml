module S = Framework_process_startup

let with_started env ~environment ~guard_sha256 settings registry run =
  S.with_started env ~environment ~expected_sha256:guard_sha256 settings registry run

let with_runner env ~environment ?(runs_as = environment) ~guard_sha256 ?on_end settings registry run =
  with_started env ~environment ~guard_sha256 settings registry @@ fun (started : S.started) ->
  Framework_process_internal.Runner.with_runner env ~environment:runs_as ~registry ~installation:started.installation
    ?on_end (fun runner -> run runner started.states)
