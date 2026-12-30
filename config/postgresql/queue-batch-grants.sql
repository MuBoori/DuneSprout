-- Apply after the optional batch migration as migration owner.
BEGIN;
GRANT SELECT, UPDATE (retained) ON public.fw_job_batch_gate_v1 TO framework_producer;
GRANT SELECT, INSERT ON public.fw_job_batches_v1 TO framework_producer;
GRANT SELECT, UPDATE (succeeded,failed) ON public.fw_job_batches_v1 TO framework_worker;
COMMIT;
