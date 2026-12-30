-- Apply as the migration owner with the optional routed chain schema.
BEGIN;
GRANT SELECT ON public.fw_job_chain_members_v1 TO framework_maintenance;
COMMIT;
