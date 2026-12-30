(* Operator audit commands over the reviewed shared composition: create the
   signing seed, verify the chain and install the store. Output is limited to
   fixed statuses, counts, positions and the public key. *)
open Cmdliner
module X = Framework_audit_command

let result r = Result.map_error (fun (f : X.failure) ->
  {Cli_output.exit_code = f.status; code = f.code; message = f.message}) r
let failure (e : Cli_output.failure) = {X.status = e.exit_code; code = e.code; message = e.message}

let key_init json = Cli_output.emit ~json "audit:key-init" (result (X.key_init ()))
let verify expect_head grant json application =
  Cli_output.emit ~json "audit:verify" (result (X.verify_granted ~application ~grant ~expect_head ()))

let store = X.store Demo_data.App_migrations.operator_audit ~pins:Demo_data.App_migrations.operator_audit_pins

let store_command operation run force grant json application =
  Cli_output.emit ~json operation (result (run store
    ~guard:(fun () -> Result.map_error failure (Migration_cli.guard ~force ~mutation:true))
    ~migration:(fun () -> Result.map_error failure (Migration_cli.config ()))
    ~application ~grant))

(* The operator grant file. Its bytes are authenticated by the operator
   signature; the file never grants anything by its location. *)
let grant = Arg.(value & opt (some string) None & info ["grant"] ~docv:"FILE"
  ~doc:"Operator grant file for this exact production invocation (framework.grant.v1). Refused in development and test.")

let commands =
  let json = Migration_cli.json in
  [
    Cli_command.make_audit_install
      ~doc:"Install the operator audit store once: its pinned migrations, grants, both key pins and installation, then the signed install entry with the bootstrap grant's use."
      ~json Term.(const (store_command "audit:install" X.install) $ Migration_cli.force $ grant $ json);
    Cli_command.make_audit_upgrade
      ~doc:"Upgrade an audit store installed before operator grants: apply its unrecorded pinned migrations, pin the operator key, then append the signed upgrade entry with the grant's use."
      ~json Term.(const (store_command "audit:upgrade" X.upgrade) $ Migration_cli.force $ grant $ json);
    Cli_command.make ~name:"audit:key-init"
      ~doc:"Exclusively create the private operator audit signing seed and print its public key."
      ~effect_kind:Workspace_write ~json_output:true ~variant:No_variant
      Term.(const (fun json _context -> key_init json) $ json);
    Cli_command.make_audit_verify
      ~doc:"Verify the signed operator audit chain with the reader login and the public key file. In production a store with an installation needs a read grant bound to it, which is neither consumed nor recorded."
      ~json
      Term.(const verify
            $ Arg.(value & opt (some string) None & info ["expect-head"] ~docv:"POSITION"
                     ~doc:"Require at least this operator-retained head position; a lower head is reported as truncated.")
            $ grant $ json);
  ]
