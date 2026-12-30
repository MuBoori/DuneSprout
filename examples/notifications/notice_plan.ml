module N = Framework_notifications
let checked = function Ok value -> value | Error _ -> invalid_arg "Invalid compiled notice plan"
let event = checked (Event_bootstrap.enum ~name:"demo.account_notice_requested" ~version:1
  [N.Summary_ready, Notice_capability.encode Summary_ready;
   N.Announcement_available, Notice_capability.encode Announcement_available] ~equal:( = ))
let delivery = checked (Event_plan.delivery event ~name:"demo.deliver_inbox_notice" ~version:1
  ~slot:0 ~order:0 ~job_name:"demo.deliver_inbox_notice" ~job_version:1)
let plan = checked (Event_plan.make event [delivery])
let job = Event_plan.job delivery
