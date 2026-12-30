-- Apply only to the dedicated private-socket recovery delivery login.
GRANT USAGE ON SCHEMA public TO framework_recovery_worker;
GRANT SELECT (id, email_key, active, generation, credential_revision), UPDATE (lock_slot)
  ON public.fw_accounts TO framework_recovery_worker;
GRANT SELECT (id, floor_ms), UPDATE (floor_ms) ON public.fw_recovery_gate TO framework_recovery_worker;
GRANT SELECT (account_id, reset_digest, generation, credential_revision, issued_ms,
              expires_ms, mail_ciphertext, mail_attempts), UPDATE (mail_ciphertext, mail_attempts)
  ON public.fw_recovery_tokens TO framework_recovery_worker;
