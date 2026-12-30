module I = Framework_process_internal
module S = Framework_process_startup

(* An unset FRAMEWORK_ENV is production (Framework_core.Configuration); an
   invalid one is treated as production too, the strictest admission. *)
let environment () =
  match Framework_core.Configuration.environment ~read:Sys.getenv_opt () with
  | Ok environment -> environment
  | Error _ -> Framework_core.Configuration.Production

let start env settings registry run =
  let environment = environment () in
  S.with_started env ~environment ~expected_sha256:Process_guard_digest.sha256 settings registry (run environment)

let with_started env settings registry run = start env settings registry (fun _ started -> run started)

let with_runner ?on_end env settings registry run =
  start env settings registry @@ fun environment (started : S.started) ->
  I.Runner.with_runner env ~environment ~registry ~installation:started.installation ?on_end
    (fun runner -> run runner started.states)
