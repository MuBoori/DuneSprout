-- Apply as the migration owner after the typed routing migration.
BEGIN;
GRANT SELECT (queue_name), INSERT (queue_name) ON public.fw_jobs TO framework_producer;
COMMIT;
