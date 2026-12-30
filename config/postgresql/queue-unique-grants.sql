-- Apply after the optional uniqueness migration as its owner.
BEGIN;
GRANT SELECT, INSERT ON public.fw_job_uniqueness_v1 TO framework_producer;
GRANT SELECT, DELETE ON public.fw_job_uniqueness_v1 TO framework_worker;
COMMIT;
