-- Additive provisioning for rotation in the existing dedicated observer database.
BEGIN;
SET LOCAL search_path = pg_catalog, pg_temp;

CREATE VIEW public.fw_wal_receiver_rotation_identity
WITH (security_invoker=true, security_barrier=true) AS
SELECT system_identifier, login, pid
FROM public.fw_wal_receiver_identity
WHERE pg_catalog.current_setting('fsync')='on'
  AND pg_catalog.current_setting('wal_receiver_status_interval')='1s';

REVOKE ALL ON public.fw_wal_receiver_rotation_identity FROM PUBLIC;
GRANT SELECT ON public.fw_wal_receiver_rotation_identity TO fw_wal_observer;
COMMIT;
