-- Provision this optional login and read-only application evidence access first.
BEGIN;
GRANT USAGE ON SCHEMA public TO framework_queue_batch_retire;
GRANT SELECT (id) ON public.fw_jobs TO framework_queue_batch_retire;
GRANT SELECT, UPDATE (retained) ON public.fw_job_batch_gate_v1 TO framework_queue_batch_retire;
GRANT SELECT, DELETE, UPDATE (lock_slot) ON public.fw_job_batches_v1 TO framework_queue_batch_retire;
COMMIT;
