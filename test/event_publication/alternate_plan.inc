module Demo_report_plan = struct
  include Demo_report_plan
  let checked = function Ok value -> value | Error _ -> failwith "alternate plan setup"
  let listener name slot order = checked (Event_plan.delivery event ~name ~version:1 ~slot ~order
    ~job_name:name ~job_version:1)
  let changed_index = listener "demo.index_report" 0 1
  let changed_audit = listener "demo.audit_report" 1 0
  let plan = checked (Event_plan.make event [changed_index;changed_audit])
  let index_job = Event_plan.job changed_index
  let audit_job = Event_plan.job changed_audit
end
