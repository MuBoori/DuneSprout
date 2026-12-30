-- Apply as migration owner after all queue migrations and provisioning the
-- dedicated local retry login. Retention uses the existing maintenance login.
BEGIN;
-- Replace earlier table-wide privileges when upgrading an existing retry login.
REVOKE SELECT ON public.fw_job_gate, public.fw_jobs, public.demo_work_items,
  public.demo_work_retries FROM framework_queue_retry;
REVOKE INSERT ON public.demo_work_retries FROM framework_queue_retry;
GRANT USAGE ON SCHEMA public TO framework_queue_retry;
GRANT SELECT (gate_key, physical, floor_ms), UPDATE (physical, floor_ms) ON public.fw_job_gate TO framework_queue_retry;
GRANT SELECT (id, op_key, job_name, version, payload, active, state, attempt, reason, floor_ms, next_ms),
  INSERT (op_key, job_name, version, payload, active, state, attempt, next_ms, floor_ms, reason, lock_slot),
  UPDATE (lock_slot) ON public.fw_jobs TO framework_queue_retry;
GRANT SELECT (id, op_key, original_job_id, mode, requested_delay_ms, pruned_job_id),
  INSERT (op_key, original_job_id, mode, requested_delay_ms)
  ON public.demo_work_items TO framework_queue_retry;
GRANT SELECT (work_item_id) ON public.demo_work_receipts TO framework_queue_retry;
GRANT USAGE ON SEQUENCE public.fw_jobs_id_seq, public.demo_work_items_id_seq TO framework_queue_retry;
GRANT SELECT (slot, source_job_id, source_item_id, operation_id, target_job_id, target_item_id, created_ms),
  INSERT (slot, source_job_id, source_item_id, operation_id, target_job_id, target_item_id, created_ms)
  ON public.demo_work_retries TO framework_queue_retry;
GRANT SELECT, DELETE ON public.demo_work_retries TO framework_maintenance;
COMMIT;
