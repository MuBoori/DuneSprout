-- Apply after the optional chain migration as migration owner.
BEGIN;
GRANT SELECT, INSERT ON public.fw_job_chain_members_v1 TO framework_producer;
GRANT SELECT ON public.fw_job_chain_members_v1 TO framework_worker;
COMMIT;
