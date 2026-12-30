-- Apply as the trusted owner of the separately provisioned floor database.
BEGIN;
SET LOCAL search_path = pg_catalog, pg_temp;

CREATE TABLE public.fw_v5_reader_floor (
  enrollment_sha384 text COLLATE "C" PRIMARY KEY CHECK (enrollment_sha384 ~ '^[a-f0-9]{96}$'),
  floor bigint NOT NULL CHECK (floor >= 0),
  reader name NOT NULL,
  reader_oid oid NOT NULL CHECK (reader_oid <> 0::oid),
  writer name NOT NULL CHECK (writer <> reader),
  writer_oid oid NOT NULL CHECK (writer_oid <> 0::oid AND writer_oid <> reader_oid)
);

CREATE FUNCTION public.fw_v5_floor_monotone() RETURNS trigger
LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp AS $$
BEGIN
  IF NEW.floor < OLD.floor
     OR pg_catalog.current_setting('fsync') <> 'on'
     OR pg_catalog.current_setting('synchronous_commit') NOT IN ('local','remote_write','on','remote_apply')
     OR pg_catalog.pg_is_in_recovery() THEN
    RAISE EXCEPTION 'v5 floor update refused' USING ERRCODE = '23514';
  END IF;
  RETURN NEW;
END
$$;
CREATE TRIGGER fw_v5_floor_monotone BEFORE UPDATE OF floor ON public.fw_v5_reader_floor
FOR EACH ROW EXECUTE FUNCTION public.fw_v5_floor_monotone();

ALTER TABLE public.fw_v5_reader_floor ENABLE ROW LEVEL SECURITY;
CREATE POLICY fw_v5_floor_select ON public.fw_v5_reader_floor FOR SELECT
USING (CURRENT_USER = SESSION_USER AND
  (SESSION_USER, (SELECT oid FROM pg_catalog.pg_roles WHERE rolname = SESSION_USER))
    IN ((reader, reader_oid), (writer, writer_oid)));
CREATE POLICY fw_v5_floor_update ON public.fw_v5_reader_floor FOR UPDATE
USING (CURRENT_USER = SESSION_USER AND
  (SESSION_USER, (SELECT oid FROM pg_catalog.pg_roles WHERE rolname = SESSION_USER)) = (writer, writer_oid))
WITH CHECK (CURRENT_USER = SESSION_USER AND
  (SESSION_USER, (SELECT oid FROM pg_catalog.pg_roles WHERE rolname = SESSION_USER)) = (writer, writer_oid));

CREATE VIEW public.fw_v5_reader_floor_authority WITH (security_invoker=true, security_barrier=true) AS
SELECT control.system_identifier, db.oid::bigint AS database_oid, principal.oid AS role_oid
FROM pg_catalog.pg_control_system() AS control
CROSS JOIN pg_catalog.pg_database AS db
CROSS JOIN pg_catalog.pg_roles AS principal
WHERE db.datname = pg_catalog.current_database()
  AND principal.rolname = SESSION_USER AND CURRENT_USER = SESSION_USER
  AND principal.rolcanlogin AND NOT principal.rolsuper AND NOT principal.rolreplication
  AND NOT principal.rolcreatedb AND NOT principal.rolcreaterole AND NOT principal.rolbypassrls
  AND NOT EXISTS (SELECT FROM pg_catalog.pg_auth_members WHERE member = principal.oid)
  AND NOT pg_catalog.has_database_privilege(SESSION_USER, db.oid, 'CREATE,TEMPORARY,CONNECT WITH GRANT OPTION')
  AND NOT pg_catalog.has_schema_privilege(SESSION_USER, 'public', 'CREATE,USAGE WITH GRANT OPTION')
  AND NOT pg_catalog.has_any_column_privilege(SESSION_USER, 'public.fw_v5_reader_floor_authority',
    'SELECT WITH GRANT OPTION')
  AND NOT pg_catalog.has_function_privilege(SESSION_USER, 'pg_catalog.pg_control_system()',
    'EXECUTE WITH GRANT OPTION')
  AND NOT CASE WHEN pg_catalog.current_setting('server_version_num')::integer >= 170000
               THEN pg_catalog.has_table_privilege(SESSION_USER, 'public.fw_v5_reader_floor', 'MAINTAIN')
               ELSE false END
  AND NOT pg_catalog.pg_is_in_recovery() AND pg_catalog.current_setting('fsync') = 'on';

CREATE VIEW public.fw_v5_reader_floor_read WITH (security_invoker=true, security_barrier=true) AS
SELECT f.enrollment_sha384, f.floor, a.system_identifier, a.database_oid
FROM public.fw_v5_reader_floor AS f JOIN public.fw_v5_reader_floor_authority AS a
  ON f.reader_oid = a.role_oid
WHERE f.reader = SESSION_USER
  AND NOT pg_catalog.has_table_privilege(SESSION_USER, 'public.fw_v5_reader_floor',
    'INSERT,UPDATE,DELETE,TRUNCATE,REFERENCES,TRIGGER')
  AND NOT pg_catalog.has_any_column_privilege(SESSION_USER, 'public.fw_v5_reader_floor',
    'INSERT,UPDATE,REFERENCES,SELECT WITH GRANT OPTION')
  AND NOT pg_catalog.has_any_column_privilege(SESSION_USER, 'public.fw_v5_reader_floor_read',
    'SELECT WITH GRANT OPTION');

CREATE VIEW public.fw_v5_reader_floor_raise WITH (security_invoker=true, security_barrier=true) AS
SELECT f.enrollment_sha384, f.floor, a.system_identifier, a.database_oid
FROM public.fw_v5_reader_floor AS f JOIN public.fw_v5_reader_floor_authority AS a
  ON f.writer_oid = a.role_oid
WHERE f.writer = SESSION_USER
  AND pg_catalog.current_setting('synchronous_commit') IN ('local','remote_write','on','remote_apply')
  AND pg_catalog.has_column_privilege(SESSION_USER, 'public.fw_v5_reader_floor', 'floor', 'UPDATE')
  AND NOT pg_catalog.has_table_privilege(SESSION_USER, 'public.fw_v5_reader_floor',
    'INSERT,DELETE,TRUNCATE,REFERENCES,TRIGGER')
  AND NOT pg_catalog.has_any_column_privilege(SESSION_USER, 'public.fw_v5_reader_floor',
    'INSERT,REFERENCES,SELECT WITH GRANT OPTION,UPDATE WITH GRANT OPTION')
  AND NOT pg_catalog.has_any_column_privilege(SESSION_USER, 'public.fw_v5_reader_floor_raise',
    'SELECT WITH GRANT OPTION')
  AND NOT EXISTS (SELECT FROM pg_catalog.pg_attribute AS attrib
    WHERE attrib.attrelid = 'public.fw_v5_reader_floor'::regclass AND attrib.attnum > 0
      AND NOT attrib.attisdropped AND attrib.attname <> 'floor'
      AND pg_catalog.has_column_privilege(SESSION_USER, attrib.attrelid, attrib.attnum, 'UPDATE'));

REVOKE ALL ON public.fw_v5_reader_floor, public.fw_v5_reader_floor_authority,
  public.fw_v5_reader_floor_read, public.fw_v5_reader_floor_raise FROM PUBLIC;
REVOKE ALL ON FUNCTION public.fw_v5_floor_monotone() FROM PUBLIC;
COMMIT;
