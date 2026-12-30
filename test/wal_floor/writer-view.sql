-- Apply inside the provisioning owner transaction before granting writer access.
CREATE VIEW public.fw_wal_floor_writer WITH (security_invoker=true, security_barrier=true) AS
SELECT cluster_id, timeline, physical_role, endpoint_key, floor FROM public.fw_wal_floor
WHERE writer = session_user
  AND writer_oid = (SELECT oid FROM pg_catalog.pg_roles WHERE rolname = session_user);
REVOKE ALL ON public.fw_wal_floor_writer FROM PUBLIC;
