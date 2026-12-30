open Framework_http_internal
val issue_plan : Reply.reservation -> Browser_fixture_contract.committed_issue -> Reply.plan
val clear_plan : Reply.reservation -> Browser_fixture_contract.committed_clear -> Reply.plan
