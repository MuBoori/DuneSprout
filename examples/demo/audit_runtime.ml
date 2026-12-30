(* The demo command gate and fatal boundary over the reviewed shared
   composition (Framework_audit_command). Nothing here prints except the
   gate's audit_unavailable envelope and the local-only production_guard and
   invalid_environment envelopes; the shared module prints the fatal and
   audit_incomplete lines. *)
module X = Framework_audit_command

let record_outcome = X.record_outcome

(* An audited invocation appends [intent] before the body runs and refuses
   with audit_unavailable (exit 4) and no effect when it cannot; afterwards
   it appends the outcome. A read-class invocation (a registered read or a
   --pretend preview) passes the shared read gate, which refuses it with
   grant_unavailable (audit_unavailable in development and test) before any
   effect while the audit store does not admit work yet. A local-only command in
   production is refused with production_guard, and under an invalid
   FRAMEWORK_ENV with the same invalid_environment envelope its body used
   to print, before the body and unaudited. *)
let refuse ~json name refusal = Cli_output.emit ~json name (match (refusal : X.refusal) with
  | Audit_unavailable -> Cli_output.fail 4 "audit_unavailable" "Operator audit unavailable; the command was not run"
  | Grant_unavailable -> Cli_output.fail 4 "grant_unavailable" "Operator grants unavailable; the command was not run"
  | Grant_mismatch -> Cli_output.fail 3 "grant_mismatch" "The audit installation does not admit this invocation")

let gate : Cli_command.gate = fun context ~name ~json admission run ->
  match admission with
  | Cli_command.Refuse_production refusal -> Cli_output.emit ~json name (Cli_output.fail 3 "production_guard" refusal)
  | Invalid_environment ->
      Cli_output.emit ~json name (Cli_output.fail 2 "invalid_environment" "Invalid framework environment")
  | Read -> X.gate_read ~operation:name ~refuse:(refuse ~json name) run
  | Run environment ->
      X.gate ~application:(Cli_command.application context) ~operation:name ~last_failure:Cli_output.last_failure
        ~refuse:(refuse ~json name) environment run

let grant_class : Cli_command.grant_class -> Framework_grant.grant_class = function
  | Read_grant -> Read
  | Write_grant -> Write
  | Migration_grant -> Migration
  | External_grant -> External

let render ~json name ({status; code; message} : X.failure) =
  Cli_output.emit ~json name (Cli_output.fail status code message)

(* The demo's production gate (spec Decision 10): a production database
   invocation runs only with a verified operator grant, consumed with its
   audit intent; development and test keep the audit rules above, and a
   grant there is refused before any effect. *)
let granted_gate ?before_verify () : Cli_command.granted_gate = fun context ~name ~json request run ->
  match request with
  | Cli_command.Admit admission -> gate context ~name ~json admission (fun () -> run None)
  | Grant_outside_production ->
      Cli_output.emit ~json name (Cli_output.fail 3 "grant_invalid" "Grants apply only in production")
  | Granted {grant_class = cls; unattended; grant; arguments} ->
      X.granted_with_grant ?before_verify ~unattended ~application:(Cli_command.application context) ~operation:name
        ~grant_class:(grant_class cls) ~grant ~arguments ~last_failure:Cli_output.last_failure
        ~fail:(render ~json name) (fun unsigned -> run (Some unsigned))

let granted = granted_gate ()

(* The fatal boundary: the reference is drawn before evaluation; without
   entropy (for example an unsupported EIO_BACKEND) the original fixed line
   is printed. *)
(* Option and command names match only in full, whatever
   CMDLINER_LEGACY_PREFIXES says. *)
let eval command = X.eval (fun () -> Cmdliner.Cmd.eval' ~catch:false ~env:X.command_environment command)
