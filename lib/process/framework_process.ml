type invocation = Framework_process_internal.Program.invocation
module Args = struct include Framework_process_internal.Args end
module Program = struct include Framework_process_internal.Program end
let invoke = Framework_process_internal.Program.invoke
module Registry = struct
  include Framework_process_internal.Registry
  let manifest = Framework_process_internal.Manifest.registry
end
module Error = struct include Framework_process_internal.Error end
module Scope = struct
  type t = Framework_process_internal.Scope.t
  let ambient = Framework_process_internal.Scope.ambient
end
type cleanup = Framework_process_internal.Runner.cleanup = Tree_clean | Group_clean
type result = Framework_process_internal.Runner.result = {
  exit_status : int; stdout : string; stderr : string; duration_ms : int; cleanup : cleanup }
type run_end = Framework_process_internal.Runner.run_end = {
  program : string; outcome : string; cleanup : cleanup option }
type runner = Framework_process_internal.Runner.t
let run = Framework_process_internal.Runner.run
let observer_failures = Framework_process_internal.Runner.observer_failures
