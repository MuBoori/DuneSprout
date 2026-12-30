type disabled_reason = Not_configured | Program_file_invalid | Path_refused | Not_native | Name_refused
  | Digest_mismatch | Guard_refused | Containment_unavailable | Changed | Cleanup_unconfirmed
type phase = Idle | Total
type t = Program_unknown | Program_disabled of disabled_reason | Overloaded | Argument_refused | Input_too_large
  | Grant_required | Grant_refused | Guard_broken | Start_failed | Exit_refused of int | Signaled
  | Timeout of phase | Output_too_large | Left_children | Outcome_unknown | Cleanup_unconfirmed

let disabled_label : disabled_reason -> string = function
  | Not_configured -> "not_configured" | Program_file_invalid -> "program_file_invalid"
  | Path_refused -> "path_refused" | Not_native -> "not_native" | Name_refused -> "name_refused"
  | Digest_mismatch -> "digest_mismatch" | Guard_refused -> "guard_refused"
  | Containment_unavailable -> "containment_unavailable" | Changed -> "changed"
  | Cleanup_unconfirmed -> "cleanup_unconfirmed"

let code = function
  | Program_unknown -> "program_unknown" | Program_disabled r -> "program_disabled:" ^ disabled_label r
  | Overloaded -> "overloaded" | Argument_refused -> "argument_refused" | Input_too_large -> "input_too_large"
  | Grant_required -> "grant_required" | Grant_refused -> "grant_refused" | Guard_broken -> "guard_broken"
  | Start_failed -> "start_failed" | Exit_refused _ -> "exit_refused" | Signaled -> "signaled"
  | Timeout Idle -> "timeout:idle" | Timeout Total -> "timeout:total"
  | Output_too_large -> "output_too_large" | Left_children -> "left_children"
  | Outcome_unknown -> "outcome_unknown" | Cleanup_unconfirmed -> "cleanup_unconfirmed"
