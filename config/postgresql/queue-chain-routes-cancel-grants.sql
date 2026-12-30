-- Apply only when enabling the dedicated routed-chain cancellation login.
BEGIN;
GRANT SELECT (queue_name) ON public.fw_jobs TO framework_queue_cancel;
COMMIT;
