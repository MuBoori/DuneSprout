-- Apply as the migration owner after provisioning the local application,
-- worker and maintenance logins. Session operations use the account bridge.
BEGIN;
GRANT USAGE ON SCHEMA public TO framework_notice_app, framework_worker, framework_maintenance;
GRANT SELECT (id,active,generation,credential_revision), UPDATE (lock_slot)
  ON public.fw_accounts TO framework_notice_app;
GRANT SELECT (gate_key,version,capacity,physical,floor_ms), UPDATE (floor_ms)
  ON public.fw_session_gate TO framework_notice_app;
GRANT SELECT (id,session_digest,csrf_digest,account_id,generation,revision,opened_ms,observed_ms,idle_end_ms,absolute_end_ms),
  UPDATE (recipient_lock) ON public.fw_sessions TO framework_notice_app;
GRANT SELECT ON public.fw_notice_inbox TO framework_notice_app;
GRANT SELECT (id,event_key,payload,event_name,event_version,plan_version,plan_count) ON public.fw_event_occurrences TO framework_notice_app;
GRANT SELECT (id,occurrence_id,op_key,slot,ordinal,listener_name,listener_version,job_name,job_version)
  ON public.fw_event_deliveries TO framework_notice_app;
GRANT SELECT (original_job_id,pruned_job_id) ON public.fw_event_deliveries TO framework_notice_app;
GRANT SELECT, UPDATE (physical,floor_ms) ON public.fw_job_gate TO framework_notice_app;
GRANT SELECT, INSERT (op_key,job_name,version,payload,active,state,attempt,next_ms,floor_ms,reason,lock_slot),
  UPDATE (lock_slot) ON public.fw_jobs TO framework_notice_app;
GRANT SELECT, UPDATE (retained) ON public.fw_event_gate TO framework_notice_app;
GRANT INSERT (event_key,event_name,event_version,payload,plan_version,plan_count)
  ON public.fw_event_occurrences TO framework_notice_app;
GRANT INSERT (occurrence_id,slot,ordinal,listener_name,listener_version,job_name,job_version,op_key,original_job_id)
  ON public.fw_event_deliveries TO framework_notice_app;
GRANT USAGE ON SEQUENCE public.fw_jobs_id_seq, public.fw_event_occurrences_id_seq,
  public.fw_event_deliveries_id_seq TO framework_notice_app;
GRANT SELECT (delivery_id) ON public.fw_event_receipts TO framework_notice_app;
GRANT INSERT (recipient_id,occurrence_id,delivery_id,request_id,public_id,content),
  UPDATE (read_ms) ON public.fw_notice_inbox TO framework_notice_app;
GRANT USAGE ON SEQUENCE public.fw_notice_inbox_id_seq TO framework_notice_app;
GRANT SELECT (id,occurrence_id,delivery_id,content,delivered_ms,read_ms), UPDATE (delivered_ms)
  ON public.fw_notice_inbox TO framework_worker;
GRANT SELECT (id,occurrence_id,delivery_id,content,delivered_ms,read_ms)
  ON public.fw_notice_inbox TO framework_maintenance;
COMMIT;
