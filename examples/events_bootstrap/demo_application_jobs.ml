module B = Queue_bootstrap
module P = Demo_report_plan
let declarations = [B.Declare Demo_work_submission.job; B.Declare P.index_job; B.Declare P.audit_job; B.Declare Notice_plan.job]
let registry = B.registry declarations (Demo_work_registry.binding :: (Demo_report_effects.bindings @ Notice_effects.bindings))

let worker ~pool = Result.bind registry (fun registry ->
  Queue_worker.create ~pool registry (Demo_work_registry.registration :: (Demo_report_effects.registrations @ Notice_effects.registrations)))

let resolve ~name ~version =
  match Demo_work_pruning.resolve_registered ~name ~version with
  | Some _ as existing -> existing
  | None -> (match Demo_report_effects.resolve ~name ~version with
      | Some _ as existing -> existing | None -> Notice_effects.resolve ~name ~version)

let prune ~pool ~limit = Queue_maintenance.prune_registered ~pool ~resolve ~limit
