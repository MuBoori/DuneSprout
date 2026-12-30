-- Private-socket registration role. Existing account records cannot be changed.
GRANT USAGE ON SCHEMA public TO framework_account_registration;
GRANT SELECT (id, email_key), INSERT (email_key, verifier, active, generation, credential_revision, lock_slot)
  ON public.fw_accounts TO framework_account_registration;
GRANT USAGE ON SEQUENCE public.fw_accounts_id_seq TO framework_account_registration;
GRANT INSERT, SELECT (account_id) ON public.fw_verified_emails TO framework_account_registration;
GRANT SELECT, UPDATE (physical, floor_ms) ON public.fw_registration_gate TO framework_account_registration;
GRANT SELECT, INSERT, DELETE, UPDATE (mail_ciphertext, mail_attempts)
  ON public.fw_registration_pending TO framework_account_registration;
GRANT SELECT, UPDATE (physical, floor_ms)
  ON public.fw_registration_request_gate, public.fw_registration_verify_gate TO framework_account_registration;
GRANT SELECT, INSERT, DELETE, UPDATE (attempts, expires)
  ON public.fw_registration_request_buckets, public.fw_registration_verify_buckets TO framework_account_registration;
