-- Apply as migration owner on the isolated scheduler example database.
BEGIN;
GRANT USAGE ON SCHEMA public TO framework_schedule_runner, framework_schedule_observer, framework_schedule_worker;

GRANT SELECT (slot,identity) ON public.fw_schedule_example_installation
  TO framework_schedule_runner, framework_schedule_observer;

GRANT SELECT (slot,pin_a,pin_b,pin_c,pin_d,pin_e,enabled,maintenance,last_minute,sequence),
  UPDATE (last_minute,sequence) ON public.fw_schedule_slots_v1 TO framework_schedule_runner;
GRANT SELECT (ring_slot,schedule_slot,minute,job_id),
  INSERT (ring_slot,schedule_slot,minute,job_id), UPDATE (minute,job_id)
  ON public.fw_schedule_receipts_v1 TO framework_schedule_runner;
GRANT SELECT (slot,pin_a,pin_b,pin_c,pin_d,pin_e,enabled,maintenance,last_minute,sequence)
  ON public.fw_schedule_slots_v1 TO framework_schedule_observer;
GRANT SELECT (schedule_slot,minute,job_id)
  ON public.fw_schedule_receipts_v1 TO framework_schedule_observer;

GRANT SELECT (gate_key,physical,floor_ms), UPDATE (physical,floor_ms)
  ON public.fw_job_gate TO framework_schedule_runner;
GRANT SELECT (id,op_key,job_name,version,payload,active,state,attempt,next_ms,floor_ms,reason),
  INSERT (op_key,job_name,version,payload,active,state,attempt,next_ms,floor_ms,reason,lock_slot), UPDATE (lock_slot)
  ON public.fw_jobs TO framework_schedule_runner;
GRANT SELECT (id,op_key,original_job_id,mode,requested_delay_ms,pruned_job_id),
  INSERT (op_key,original_job_id,mode,requested_delay_ms)
  ON public.demo_work_items TO framework_schedule_runner;
GRANT SELECT (work_item_id) ON public.demo_work_receipts TO framework_schedule_runner;
GRANT USAGE ON SEQUENCE public.fw_jobs_id_seq, public.demo_work_items_id_seq TO framework_schedule_runner;

GRANT SELECT, UPDATE (state,active,attempt,next_ms,floor_ms,payload,reason)
  ON public.fw_jobs TO framework_schedule_worker;
GRANT SELECT (id,op_key,original_job_id,mode,pruned_job_id)
  ON public.demo_work_items TO framework_schedule_worker;
GRANT SELECT (work_item_id), INSERT (work_item_id)
  ON public.demo_work_receipts TO framework_schedule_worker;
GRANT USAGE ON SEQUENCE public.demo_work_receipts_id_seq TO framework_schedule_worker;
COMMIT;
