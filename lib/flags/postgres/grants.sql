-- Run as migration owner after provisioning dedicated, non-inheriting logins.
BEGIN;
GRANT USAGE ON SCHEMA public TO framework_flag_reader, framework_flag_operator;
GRANT SELECT ON public.fw_flags_gate, public.fw_flags_pin, public.fw_flag_assignments,
  public.fw_flag_overrides TO framework_flag_reader, framework_flag_operator;
GRANT UPDATE(guard) ON public.fw_flags_gate TO framework_flag_reader, framework_flag_operator;
GRANT INSERT(address,label) ON public.fw_flag_assignments TO framework_flag_reader;
GRANT DELETE ON public.fw_flag_assignments TO framework_flag_operator;
GRANT INSERT(address,label), UPDATE(label), DELETE ON public.fw_flag_overrides TO framework_flag_operator;
GRANT UPDATE(revision) ON public.fw_flags_gate TO framework_flag_operator;
GRANT SELECT, INSERT ON public.fw_flag_audit TO framework_flag_operator;
COMMIT;
