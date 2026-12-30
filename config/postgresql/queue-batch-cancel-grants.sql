-- Provision this optional login and read-only application evidence access first.
BEGIN;
GRANT USAGE ON SCHEMA public TO framework_queue_batch_cancel;
GRANT SELECT (id,op_key,job_name,version,payload,active,state,attempt,reason,floor_ms,next_ms),
  UPDATE (active,state,reason,payload,floor_ms,next_ms) ON public.fw_jobs TO framework_queue_batch_cancel;
GRANT SELECT, UPDATE (cancelled) ON public.fw_job_batches_v1 TO framework_queue_batch_cancel;
COMMIT;
