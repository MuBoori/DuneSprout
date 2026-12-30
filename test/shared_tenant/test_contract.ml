open Framework_db
module T = Account_service.Shared_tenant
let run_read (grant : Account_service.Recipient.read Account_service.Recipient.grant) =
  T.read grant
let run_change (grant : Account_service.Recipient.change Account_service.Recipient.grant) =
  T.change grant
let () =
  ignore run_read; ignore run_change;
  assert (List.length Schema.Shared_tenant_v1.authority > 0)
