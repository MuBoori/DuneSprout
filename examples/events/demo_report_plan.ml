type mode = Summary | Count
let reviewed = function Ok value -> value | Error _ -> invalid_arg "Invalid compiled report plan"
let event = reviewed (Event_bootstrap.enum ~name:"demo.report_requested" ~version:1
  [Summary, "summary"; Count, "count"] ~equal:( = ))
let listener name slot =
  reviewed (Event_plan.delivery event ~name ~version:1 ~slot ~order:slot ~job_name:name ~job_version:1)
let index = listener "demo.index_report" 0
let audit = listener "demo.audit_report" 1
let plan = reviewed (Event_plan.make event [index; audit])
let index_job = Event_plan.job index
let audit_job = Event_plan.job audit
let encode mode = match Event_bootstrap.encode event mode with
  | Some code -> code | None -> invalid_arg "Invalid compiled report mode"
let decode = Event_bootstrap.decode event
