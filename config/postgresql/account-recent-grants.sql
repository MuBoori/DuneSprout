-- Apply as the account migration owner after provisioning the distinct
-- private LOGIN framework_account_recent and granting database CONNECT.
BEGIN;
SET LOCAL search_path = pg_catalog, pg_temp;
CREATE TABLE public.fw_recent_password (
  session_id bigint PRIMARY KEY REFERENCES public.fw_sessions(id) ON DELETE CASCADE,
  purpose text COLLATE pg_catalog."C" NOT NULL CHECK (purpose ~ '^[a-z_][a-z0-9_]{0,62}$'),
  generation bigint NOT NULL CHECK (generation > 0),
  credential_revision bigint NOT NULL CHECK (credential_revision > 0),
  confirmed_ms bigint NOT NULL CHECK (confirmed_ms BETWEEN 0 AND 253402300499999),
  expires_ms bigint NOT NULL CHECK (expires_ms = confirmed_ms + 300000)
);
REVOKE ALL ON public.fw_recent_password FROM PUBLIC;

GRANT USAGE ON SCHEMA public TO framework_account_recent;
GRANT SELECT, UPDATE (lock_slot) ON public.fw_accounts TO framework_account_recent;
GRANT SELECT, INSERT, DELETE, UPDATE (observed_ms,idle_end_ms,revision)
  ON public.fw_sessions TO framework_account_recent;
GRANT SELECT, UPDATE (physical,floor_ms)
  ON public.fw_session_gate, public.fw_form_gate, public.fw_login_gate TO framework_account_recent;
GRANT SELECT, INSERT, DELETE, UPDATE (attempts,expires)
  ON public.fw_form_buckets, public.fw_login_buckets TO framework_account_recent;
GRANT USAGE ON SEQUENCE public.fw_sessions_id_seq TO framework_account_recent;
GRANT SELECT, INSERT, UPDATE (purpose,generation,credential_revision,confirmed_ms,expires_ms)
  ON public.fw_recent_password TO framework_account_recent;
COMMIT;
