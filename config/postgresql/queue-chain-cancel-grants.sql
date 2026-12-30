-- Apply only for a dedicated reviewed chain cancellation login.
-- The application grants that login read access to its operation/receipt evidence.
BEGIN;
GRANT USAGE ON SCHEMA public TO framework_queue_cancel;
GRANT SELECT (id,op_key,job_name,version,payload,active,state,attempt,reason,floor_ms,next_ms),
  UPDATE (active,state,reason,payload,floor_ms,next_ms) ON public.fw_jobs TO framework_queue_cancel;
GRANT SELECT ON public.fw_job_chain_members_v1 TO framework_queue_cancel;
COMMIT;
