-- Apply after the optional Queue_storage.Trace.install migration.
-- The producer's INSERT RETURNING uses only SELECT on job_id.
BEGIN;
GRANT INSERT (job_id, trace_id), SELECT (job_id)
  ON public.fw_job_trace_v1 TO framework_producer;
GRANT SELECT (job_id, trace_id)
  ON public.fw_job_trace_v1 TO framework_worker;
COMMIT;
