let () =
  let open Cmdliner in
  let command = Cmd.v (Cmd.info "fixture:lifecycle") Lifecycle_fixture.term in
  exit (Cmd.eval' (Cmd.group (Cmd.info "fixture" ~version:"0.1.0") [command]))
