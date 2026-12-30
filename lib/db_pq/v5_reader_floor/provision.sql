-- Run in the fresh authority database after applying schema.sql.
\set ON_ERROR_STOP on
BEGIN;
SET LOCAL search_path = pg_catalog, pg_temp;
DO $guard$
BEGIN
  IF pg_catalog.current_database() <> 'v5_floor' THEN
    RAISE EXCEPTION 'reader floor provisioning requires the v5_floor database';
  END IF;
END
$guard$;

CREATE ROLE v5_floor_reader LOGIN;
CREATE ROLE v5_floor_writer LOGIN;
REVOKE ALL ON DATABASE v5_floor FROM PUBLIC;
REVOKE ALL ON SCHEMA public FROM PUBLIC;
GRANT CONNECT ON DATABASE v5_floor TO v5_floor_reader, v5_floor_writer;
GRANT USAGE ON SCHEMA public TO v5_floor_reader, v5_floor_writer;
GRANT EXECUTE ON FUNCTION pg_catalog.pg_control_system() TO v5_floor_reader, v5_floor_writer;

INSERT INTO public.fw_v5_reader_floor
  (enrollment_sha384, floor, reader, reader_oid, writer, writer_oid)
VALUES (:'enrollment_sha384', :'initial_floor'::bigint,
  'v5_floor_reader', 'v5_floor_reader'::regrole::oid,
  'v5_floor_writer', 'v5_floor_writer'::regrole::oid);

GRANT SELECT (enrollment_sha384, floor, reader, reader_oid)
  ON public.fw_v5_reader_floor TO v5_floor_reader;
GRANT SELECT (enrollment_sha384, floor, writer, writer_oid), UPDATE (floor)
  ON public.fw_v5_reader_floor TO v5_floor_writer;
GRANT SELECT ON public.fw_v5_reader_floor_authority TO v5_floor_reader, v5_floor_writer;
GRANT SELECT ON public.fw_v5_reader_floor_read TO v5_floor_reader;
GRANT SELECT ON public.fw_v5_reader_floor_raise TO v5_floor_writer;
COMMIT;
