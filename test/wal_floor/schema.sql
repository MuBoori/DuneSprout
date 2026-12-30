-- Operator provisioning for an owned, dedicated floor database.
BEGIN;
SET LOCAL search_path = pg_catalog, pg_temp;

CREATE TABLE public.fw_wal_floor (
  cluster_id text COLLATE "C" NOT NULL CHECK (
    cluster_id ~ '^[1-9][0-9]{0,19}$' AND cluster_id::numeric <= 18446744073709551615
  ),
  timeline bigint NOT NULL CHECK (timeline BETWEEN 1 AND 4294967295),
  physical_role text COLLATE "C" NOT NULL CHECK (physical_role ~ '^[a-z][a-z0-9_]{0,62}$'),
  endpoint_key text COLLATE "C" NOT NULL CHECK (endpoint_key ~ '^[a-z][a-z0-9_-]{0,62}$'),
  floor bigint NOT NULL CHECK (floor >= 0),
  reader name NOT NULL,
  reader_oid oid NOT NULL CHECK (reader_oid <> 0::oid),
  writer name NOT NULL CHECK (writer <> reader),
  writer_oid oid NOT NULL CHECK (writer_oid <> 0::oid AND writer_oid <> reader_oid),
  PRIMARY KEY (cluster_id, timeline, physical_role, endpoint_key)
);

CREATE FUNCTION public.fw_wal_floor_protect() RETURNS trigger
LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp AS $$
BEGIN
  IF NEW.floor < OLD.floor THEN
    RAISE EXCEPTION 'floor rollback refused' USING ERRCODE = '23514';
  END IF;
  RETURN NEW;
END
$$;
CREATE TRIGGER fw_wal_floor_protect BEFORE UPDATE OF floor ON public.fw_wal_floor
FOR EACH ROW EXECUTE FUNCTION public.fw_wal_floor_protect();
REVOKE ALL ON FUNCTION public.fw_wal_floor_protect() FROM PUBLIC;

ALTER TABLE public.fw_wal_floor ENABLE ROW LEVEL SECURITY;
CREATE POLICY fw_wal_floor_read ON public.fw_wal_floor FOR SELECT
USING (
  (session_user, (SELECT oid FROM pg_roles WHERE rolname = session_user))
    IN ((reader, reader_oid), (writer, writer_oid))
);
CREATE POLICY fw_wal_floor_raise ON public.fw_wal_floor FOR UPDATE
USING (
  (session_user, (SELECT oid FROM pg_roles WHERE rolname = session_user))
    = (writer, writer_oid)
)
WITH CHECK (
  (session_user, (SELECT oid FROM pg_roles WHERE rolname = session_user))
    = (writer, writer_oid)
);
REVOKE ALL ON public.fw_wal_floor FROM PUBLIC;
COMMIT;
