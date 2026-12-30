-- Apply only for a separately reviewed recovery bootstrap role.
-- The ordinary account runtime retains its existing read/lock-only grants.
GRANT USAGE ON SCHEMA public TO framework_account_recovery;
GRANT SELECT (id, email_key, active, generation, credential_revision)
  ON public.fw_accounts TO framework_account_recovery;
GRANT UPDATE (lock_slot, verifier, generation, credential_revision)
  ON public.fw_accounts TO framework_account_recovery;
GRANT SELECT, UPDATE (floor_ms) ON public.fw_recovery_gate TO framework_account_recovery;
GRANT SELECT, INSERT, DELETE, UPDATE (expires_ms)
  ON public.fw_recovery_tokens TO framework_account_recovery;
GRANT UPDATE (mail_ciphertext, mail_attempts) ON public.fw_recovery_tokens TO framework_account_recovery;
GRANT SELECT, UPDATE (physical, floor_ms)
  ON public.fw_recovery_request_gate, public.fw_recovery_redeem_gate TO framework_account_recovery;
GRANT SELECT, INSERT, DELETE, UPDATE (attempts, expires)
  ON public.fw_recovery_request_buckets, public.fw_recovery_redeem_buckets TO framework_account_recovery;
