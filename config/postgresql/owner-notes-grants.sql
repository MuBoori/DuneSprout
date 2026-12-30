-- Apply as migration owner after provisioning the private local application login.
BEGIN;
GRANT USAGE ON SCHEMA public TO framework_owner_notes;
GRANT SELECT (id,active,generation,credential_revision), UPDATE (lock_slot)
  ON public.fw_accounts TO framework_owner_notes;
GRANT SELECT (gate_key,version,capacity,physical,floor_ms), UPDATE (floor_ms)
  ON public.fw_session_gate TO framework_owner_notes;
GRANT SELECT (id,session_digest,csrf_digest,account_id,generation,revision,opened_ms,observed_ms,idle_end_ms,absolute_end_ms),
  UPDATE (recipient_lock) ON public.fw_sessions TO framework_owner_notes;
GRANT SELECT (id,owner_id,revision,body), INSERT (owner_id,revision,body),
  UPDATE (revision,body), DELETE ON public.fw_owner_notes TO framework_owner_notes;
GRANT USAGE ON SEQUENCE public.fw_owner_notes_id_seq TO framework_owner_notes;
COMMIT;
