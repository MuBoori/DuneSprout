-- Apply as the owner of the dedicated, private enrollment database.
BEGIN;
SET LOCAL search_path = pg_catalog, pg_temp;

CREATE TABLE public.fw_private_pair_binding (
  binding_key text COLLATE "C" PRIMARY KEY CHECK (
    binding_key ~ '^[a-z][a-z0-9_]{0,62}/[a-z][a-z0-9_]{0,62}$'
  ),
  fingerprint text COLLATE "C" NOT NULL CHECK (fingerprint ~ '^[a-f0-9]{96}$'),
  reader_login text COLLATE "C" NOT NULL,
  reader_oid oid NOT NULL,
  provisioner_login text COLLATE "C" NOT NULL CHECK (provisioner_login <> reader_login),
  provisioner_oid oid NOT NULL CHECK (provisioner_oid <> reader_oid)
);

CREATE FUNCTION public.fw_private_pair_bind_principals() RETURNS trigger
LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp AS $$
BEGIN
  IF current_user <> session_user OR current_setting('synchronous_commit') <> 'on'
     OR current_setting('fsync') <> 'on' THEN
    RAISE EXCEPTION 'private enrollment refused' USING ERRCODE = '23514';
  END IF;
  SELECT oid INTO NEW.reader_oid FROM pg_roles
    WHERE rolname::text = NEW.reader_login AND rolcanlogin AND NOT rolsuper
      AND NOT rolreplication AND NOT rolcreatedb AND NOT rolcreaterole AND NOT rolbypassrls
      AND NOT EXISTS (SELECT FROM pg_auth_members WHERE member=pg_roles.oid);
  NEW.provisioner_login := session_user;
  SELECT oid INTO NEW.provisioner_oid FROM pg_roles
    WHERE rolname = session_user AND rolcanlogin AND NOT rolsuper
      AND NOT rolreplication AND NOT rolcreatedb AND NOT rolcreaterole AND NOT rolbypassrls
      AND NOT EXISTS (SELECT FROM pg_auth_members WHERE member=pg_roles.oid);
  RETURN NEW;
END
$$;
CREATE TRIGGER fw_private_pair_bind_principals BEFORE INSERT ON public.fw_private_pair_binding
FOR EACH ROW EXECUTE FUNCTION public.fw_private_pair_bind_principals();

CREATE FUNCTION public.fw_private_pair_refuse_mutation() RETURNS trigger
LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp AS $$
BEGIN
  RAISE EXCEPTION 'private enrollment is immutable' USING ERRCODE = '23514';
END
$$;
CREATE TRIGGER fw_private_pair_immutable BEFORE UPDATE OR DELETE OR TRUNCATE ON public.fw_private_pair_binding
FOR EACH STATEMENT EXECUTE FUNCTION public.fw_private_pair_refuse_mutation();

ALTER TABLE public.fw_private_pair_binding ENABLE ROW LEVEL SECURITY;
CREATE POLICY fw_private_pair_select ON public.fw_private_pair_binding FOR SELECT
USING (
  (reader_login = session_user::text AND reader_oid = (SELECT oid FROM pg_roles WHERE rolname = session_user))
  OR (provisioner_login = session_user::text AND provisioner_oid = (SELECT oid FROM pg_roles WHERE rolname = session_user))
);
CREATE POLICY fw_private_pair_insert ON public.fw_private_pair_binding FOR INSERT
WITH CHECK (
  provisioner_login = session_user::text AND provisioner_oid = (SELECT oid FROM pg_roles WHERE rolname = session_user)
);

CREATE VIEW public.fw_private_pair_reader WITH (security_invoker=true, security_barrier=true) AS
SELECT binding_key, fingerprint FROM public.fw_private_pair_binding
WHERE reader_login = session_user::text
  AND reader_oid = (SELECT oid FROM pg_roles WHERE rolname = session_user
    AND rolcanlogin AND NOT rolsuper AND NOT rolreplication AND NOT rolcreatedb
    AND NOT rolcreaterole AND NOT rolbypassrls
    AND NOT EXISTS (SELECT FROM pg_auth_members WHERE member=pg_roles.oid))
  AND current_user = session_user
  AND NOT has_database_privilege(session_user, current_database(), 'CREATE,TEMPORARY,CONNECT WITH GRANT OPTION')
  AND NOT has_schema_privilege(session_user, 'public', 'CREATE,USAGE WITH GRANT OPTION')
  AND NOT has_any_column_privilege(session_user, 'public.fw_private_pair_binding', 'SELECT WITH GRANT OPTION')
  AND NOT has_any_column_privilege(session_user, 'public.fw_private_pair_reader', 'SELECT WITH GRANT OPTION')
  AND NOT has_table_privilege(session_user, 'public.fw_private_pair_binding',
    'INSERT,UPDATE,DELETE,TRUNCATE,REFERENCES,TRIGGER')
  AND NOT has_any_column_privilege(session_user, 'public.fw_private_pair_binding',
    'INSERT,UPDATE,REFERENCES');

CREATE VIEW public.fw_private_pair_provisioner WITH (security_invoker=true, security_barrier=true) AS
SELECT binding_key, fingerprint FROM public.fw_private_pair_binding
WHERE provisioner_login = session_user::text
  AND provisioner_oid = (SELECT oid FROM pg_roles WHERE rolname = session_user)
  AND reader_oid = (SELECT oid FROM pg_roles WHERE rolname::text = reader_login AND rolcanlogin)
  AND current_user = session_user;

REVOKE ALL ON public.fw_private_pair_binding, public.fw_private_pair_reader,
  public.fw_private_pair_provisioner FROM PUBLIC;
REVOKE EXECUTE ON FUNCTION public.fw_private_pair_bind_principals(),
  public.fw_private_pair_refuse_mutation() FROM PUBLIC;
COMMIT;
