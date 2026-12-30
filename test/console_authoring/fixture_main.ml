let () =
  let open Cmdliner in
  let cmd = Cmd.v (Cmd.info "fixture:console") Fixture.term in
  exit (Cmd.eval' (Cmd.group (Cmd.info "fixture" ~version:"0.1.0") [cmd]))
