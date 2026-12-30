-- Apply as migration owner after provisioning the two distinct login roles.
BEGIN;
GRANT USAGE ON SCHEMA public TO framework_owner_notes, framework_queue_worker;
GRANT SELECT, UPDATE (physical, floor_ms) ON public.fw_job_gate
  TO framework_owner_notes;
GRANT SELECT, INSERT (op_key, job_name, version, payload, active, state, attempt, next_ms, floor_ms, reason, lock_slot),
  UPDATE (lock_slot) ON public.fw_jobs TO framework_owner_notes;
GRANT SELECT, INSERT (op_key, original_job_id, mode, requested_delay_ms)
  ON public.fw_native_items TO framework_owner_notes;
GRANT SELECT (work_item_id) ON public.fw_native_receipts TO framework_owner_notes;
GRANT USAGE ON SEQUENCE public.fw_jobs_id_seq, public.fw_native_items_id_seq TO framework_owner_notes;

GRANT SELECT, UPDATE (state, active, attempt, next_ms, floor_ms, payload, reason)
  ON public.fw_jobs TO framework_queue_worker;
GRANT SELECT ON public.fw_native_items TO framework_queue_worker;
GRANT SELECT, INSERT (work_item_id) ON public.fw_native_receipts TO framework_queue_worker;
GRANT USAGE ON SEQUENCE public.fw_native_receipts_id_seq TO framework_queue_worker;

COMMIT;
