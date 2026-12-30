-- Apply as migration owner to the dedicated local queue roles.
BEGIN;
GRANT USAGE ON SCHEMA public TO framework_producer, framework_worker, framework_maintenance;
GRANT SELECT, UPDATE (retained) ON public.fw_event_gate TO framework_producer;
GRANT INSERT (event_key,event_name,event_version,payload,plan_version,plan_count)
  ON public.fw_event_occurrences TO framework_producer;
GRANT INSERT (occurrence_id,slot,ordinal,listener_name,listener_version,job_name,job_version,op_key,original_job_id)
  ON public.fw_event_deliveries TO framework_producer;
GRANT INSERT (occurrence_id) ON public.demo_report_requests TO framework_producer;
GRANT USAGE ON SEQUENCE public.fw_event_occurrences_id_seq, public.fw_event_deliveries_id_seq,
  public.demo_report_requests_id_seq TO framework_producer;

GRANT SELECT ON public.fw_event_occurrences, public.fw_event_deliveries, public.demo_report_requests
  TO framework_producer, framework_worker, framework_maintenance;
GRANT SELECT (delivery_id,report_id) ON public.demo_report_index, public.demo_report_audit
  TO framework_producer, framework_worker, framework_maintenance;
GRANT SELECT (delivery_id) ON public.fw_event_receipts
  TO framework_producer, framework_worker, framework_maintenance;
GRANT UPDATE (pruned_job_id) ON public.fw_event_deliveries TO framework_maintenance;
GRANT INSERT (delivery_id,report_id) ON public.demo_report_index, public.demo_report_audit TO framework_worker;
GRANT INSERT (delivery_id) ON public.fw_event_receipts TO framework_worker;
GRANT USAGE ON SEQUENCE public.demo_report_index_id_seq, public.demo_report_audit_id_seq,
  public.fw_event_receipts_id_seq TO framework_worker;
COMMIT;
