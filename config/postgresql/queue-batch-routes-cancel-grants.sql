-- Apply only when enabling the dedicated named batch cancellation login.
BEGIN;
GRANT SELECT (queue_name) ON public.fw_jobs TO framework_queue_batch_cancel;
COMMIT;
