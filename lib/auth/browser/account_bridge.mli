open Framework_http_internal
val issue_plan : Reply.reservation -> Account_service.committed_issue -> Reply.plan
val clear_plan : Reply.reservation -> Account_service.committed_clear -> Reply.plan
val form_plan : Reply.reservation -> Account_service.approved_form -> Reply.plan
val redirect_plan : Reply.reservation -> Account_service.approved_redirect -> Reply.plan
