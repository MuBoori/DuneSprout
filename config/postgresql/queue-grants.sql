-- Apply as migration owner after provisioning the three distinct login roles.
BEGIN;
GRANT USAGE ON SCHEMA public TO framework_producer, framework_worker, framework_maintenance;
GRANT SELECT, UPDATE (physical, floor_ms) ON public.fw_job_gate
  TO framework_producer, framework_maintenance;
GRANT SELECT, INSERT (op_key, job_name, version, payload, active, state, attempt, next_ms, floor_ms, reason, lock_slot),
  UPDATE (lock_slot) ON public.fw_jobs TO framework_producer;
GRANT SELECT, INSERT (op_key, original_job_id, mode, requested_delay_ms)
  ON public.demo_work_items TO framework_producer;
GRANT SELECT (work_item_id) ON public.demo_work_receipts TO framework_producer;
GRANT USAGE ON SEQUENCE public.fw_jobs_id_seq, public.demo_work_items_id_seq TO framework_producer;

GRANT SELECT, UPDATE (state, active, attempt, next_ms, floor_ms, payload, reason)
  ON public.fw_jobs TO framework_worker;
GRANT SELECT ON public.demo_work_items TO framework_worker;
GRANT SELECT, INSERT (work_item_id) ON public.demo_work_receipts TO framework_worker;
GRANT USAGE ON SEQUENCE public.demo_work_receipts_id_seq TO framework_worker;

GRANT SELECT, DELETE, UPDATE (lock_slot) ON public.fw_jobs TO framework_maintenance;
GRANT SELECT, UPDATE (pruned_job_id) ON public.demo_work_items TO framework_maintenance;
GRANT SELECT (work_item_id) ON public.demo_work_receipts TO framework_maintenance;
COMMIT;
