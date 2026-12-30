-- Apply after queue uniqueness and ordinary retry grants, as migration owner.
GRANT SELECT, INSERT ON public.fw_job_uniqueness_v1 TO framework_queue_retry;
