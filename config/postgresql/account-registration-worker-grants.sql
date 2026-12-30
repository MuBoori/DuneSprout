-- Dedicated private-socket delivery login. Apply with the migration role.
GRANT USAGE ON SCHEMA public TO framework_registration_worker;
GRANT SELECT (id, email_key) ON public.fw_accounts TO framework_registration_worker;
GRANT SELECT, UPDATE (physical, floor_ms) ON public.fw_registration_gate TO framework_registration_worker;
GRANT SELECT, DELETE, UPDATE (mail_ciphertext, mail_attempts)
  ON public.fw_registration_pending TO framework_registration_worker;
