-- Offline only, after restoring the preprovisioned starter without
-- public.fw_sessions data. See docs/verification/restore-drill.md.
-- Use the migration owner, psql -X -v ON_ERROR_STOP=1 and a fresh connection.
BEGIN;
SET LOCAL search_path = pg_catalog;
SET LOCAL lock_timeout = '2s';
SET LOCAL statement_timeout = '10s';
SET LOCAL row_security = off;
LOCK TABLE public.fw_session_gate, public.fw_sessions IN ACCESS EXCLUSIVE MODE;
DO $restore$
BEGIN
  IF current_user <> 'framework_migrator' OR session_user <> current_user
     OR EXISTS (SELECT FROM pg_roles WHERE rolname = current_user AND rolsuper)
     OR EXISTS (SELECT FROM pg_class WHERE oid IN
                ('public.fw_session_gate'::regclass, 'public.fw_sessions'::regclass)
                AND (relowner <> current_user::regrole OR relkind <> 'r')) THEN
    RAISE EXCEPTION 'Expected the starter migration owner' USING ERRCODE = '42501';
  END IF;
  IF EXISTS (SELECT FROM public.fw_sessions)
     OR (SELECT count(*) FROM public.fw_session_gate) <> 1 THEN
    RAISE EXCEPTION 'Expected no sessions and one session gate' USING ERRCODE = '23514';
  END IF;
  IF EXISTS (SELECT FROM pg_roles WHERE rolcanlogin AND NOT rolsuper
             AND rolname <> current_user
             AND has_database_privilege(oid, current_database(), 'CONNECT'))
     OR EXISTS (SELECT FROM pg_stat_activity WHERE datname = current_database()
                AND pid <> pg_backend_pid()) THEN
    RAISE EXCEPTION 'Restore target is not isolated' USING ERRCODE = '55006';
  END IF;
  -- Preserve the clock floor, sequence and all login and form quotas.
  UPDATE public.fw_session_gate SET physical = 0
    WHERE gate_key = 1 AND version = 1 AND capacity = 256
      AND physical BETWEEN 0 AND capacity;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Unexpected session gate' USING ERRCODE = '23514';
  END IF;
END
$restore$;
COMMIT;
