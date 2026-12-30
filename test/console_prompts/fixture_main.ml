let () =
  let open Cmdliner in
  let run = Term.(const (fun body -> body ()) $ Prompt_fixture.term) in
  let command = Cmd.v (Cmd.info "fixture:prompt") run in
  exit (Cmd.eval' (Cmd.group (Cmd.info "fixture" ~version:"0.1.0") [command]))
