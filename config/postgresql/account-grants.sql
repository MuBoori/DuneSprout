-- Apply as the migration owner after provisioning the two private login roles.
BEGIN;
GRANT USAGE ON SCHEMA public TO framework_account, framework_account_setup;
GRANT SELECT, UPDATE (lock_slot) ON public.fw_accounts TO framework_account;
GRANT SELECT, INSERT, DELETE, UPDATE (observed_ms,idle_end_ms,revision)
  ON public.fw_sessions TO framework_account;
GRANT SELECT, UPDATE (physical,floor_ms)
  ON public.fw_session_gate, public.fw_form_gate, public.fw_login_gate TO framework_account;
GRANT SELECT, INSERT, DELETE, UPDATE (attempts,expires)
  ON public.fw_form_buckets, public.fw_login_buckets TO framework_account;
GRANT USAGE ON SEQUENCE public.fw_sessions_id_seq TO framework_account;
GRANT SELECT (id,email_key), INSERT (email_key,verifier,active,generation,credential_revision,lock_slot)
  ON public.fw_accounts TO framework_account_setup;
GRANT USAGE ON SEQUENCE public.fw_accounts_id_seq TO framework_account_setup;
COMMIT;
