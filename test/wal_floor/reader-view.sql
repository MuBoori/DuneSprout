-- Apply inside the provisioning owner transaction before granting reader access.
CREATE VIEW public.fw_wal_floor_reader WITH (security_invoker=true, security_barrier=true) AS
SELECT cluster_id, timeline, physical_role, endpoint_key, floor FROM public.fw_wal_floor
WHERE reader=session_user AND reader_oid=(SELECT oid FROM pg_catalog.pg_roles WHERE rolname=session_user)
  AND NOT pg_catalog.has_table_privilege(session_user, 'public.fw_wal_floor',
    'INSERT,UPDATE,DELETE,TRUNCATE,REFERENCES,TRIGGER')
  AND NOT pg_catalog.has_any_column_privilege(session_user, 'public.fw_wal_floor',
    'INSERT,UPDATE,REFERENCES');
REVOKE ALL ON public.fw_wal_floor_reader FROM PUBLIC;
