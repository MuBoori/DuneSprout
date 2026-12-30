-- Additive provisioning in the standby observer database on the primary.
BEGIN;
SET LOCAL search_path = pg_catalog, pg_temp;

CREATE VIEW public.fw_wal_seed_readiness
WITH (security_invoker=true, security_barrier=true) AS
SELECT scope.system_identifier, session_user::text AS login
FROM public.fw_wal_observer_scope AS scope
WHERE scope.login=session_user AND current_user=session_user
  AND scope.login_oid=(SELECT oid FROM pg_catalog.pg_roles WHERE rolname=session_user)
  AND NOT EXISTS (SELECT 1 FROM pg_catalog.pg_auth_members WHERE member=scope.login_oid)
  AND pg_catalog.pg_is_in_recovery()
  AND pg_catalog.current_setting('in_hot_standby')='on'
  AND pg_catalog.current_setting('transaction_read_only')='on';

REVOKE ALL ON public.fw_wal_seed_readiness FROM PUBLIC;
GRANT SELECT ON public.fw_wal_seed_readiness TO fw_wal_observer;
COMMIT;
