-- Apply as migration owner after the optional named batch migration.
BEGIN;
GRANT SELECT (batch_key,plan_identity,job_ids,members,succeeded,failed,cancelled)
  ON public.fw_job_batches_v1 TO framework_maintenance;
COMMIT;
