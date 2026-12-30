-- Apply in the writer database as the reviewed metadata owner. First
-- provision framework_read_fence_observer as a dedicated NOLOGIN role.
BEGIN;
SET LOCAL search_path = pg_catalog, pg_temp;
SET LOCAL lock_timeout = '2s';

-- Role catalogs are shared across databases. Prevent a concurrent role or
-- membership change from invalidating the check before the grant commits.
LOCK TABLE pg_catalog.pg_authid, pg_catalog.pg_auth_members IN SHARE ROW EXCLUSIVE MODE;
DO $guard$
DECLARE
    observer oid;
    stats oid;
    memberships integer;
    version integer := pg_catalog.current_setting('server_version_num')::integer;
BEGIN
    SELECT oid INTO observer FROM pg_catalog.pg_roles
    WHERE rolname = 'framework_read_fence_observer'
      AND rolinherit AND NOT (rolcanlogin OR rolsuper OR rolcreatedb OR rolcreaterole
                              OR rolreplication OR rolbypassrls);
    SELECT oid INTO stats FROM pg_catalog.pg_roles WHERE rolname = 'pg_read_all_stats';
    IF observer IS NULL OR stats IS NULL
       OR EXISTS (SELECT 1 FROM pg_catalog.pg_auth_members WHERE roleid = observer)
       OR EXISTS (
           SELECT 1 FROM pg_catalog.pg_auth_members AS membership
           WHERE member = observer
             AND (roleid <> stats OR admin_option OR
                  (version >= 160000 AND
                   (pg_catalog.to_jsonb(membership)->>'inherit_option' IS DISTINCT FROM 'true'
                    OR pg_catalog.to_jsonb(membership)->>'set_option' IS DISTINCT FROM 'false')))
       )
    THEN
        RAISE EXCEPTION 'read-fence setup requires a dedicated observer role'
            USING ERRCODE = '42501';
    END IF;
    SELECT count(*) INTO memberships FROM pg_catalog.pg_auth_members WHERE member = observer;
    IF memberships > 1 THEN
        RAISE EXCEPTION 'read-fence setup requires one observer authority'
            USING ERRCODE = '42501';
    ELSIF memberships = 0 THEN
        IF version >= 160000 THEN
            EXECUTE 'GRANT pg_read_all_stats TO framework_read_fence_observer WITH INHERIT TRUE, SET FALSE';
        ELSE
            GRANT pg_read_all_stats TO framework_read_fence_observer;
        END IF;
    END IF;
END
$guard$;

CREATE SCHEMA framework_read_fence AUTHORIZATION framework_read_fence_observer;
REVOKE ALL ON SCHEMA framework_read_fence FROM PUBLIC;

-- Only this fixed no-argument projection can access the receiver detail.
-- Grant neither the owner role nor pg_read_all_stats to business roles.
GRANT SELECT ON pg_catalog.pg_stat_wal_receiver TO framework_read_fence_observer;
GRANT EXECUTE ON FUNCTION pg_catalog.pg_stat_get_wal_receiver() TO framework_read_fence_observer;

CREATE FUNCTION framework_read_fence.receiver_timeline()
RETURNS bigint
LANGUAGE sql VOLATILE SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $body$
    SELECT receiver.received_tli::bigint & 4294967295::bigint
    FROM pg_catalog.pg_stat_wal_receiver AS receiver
    WHERE pg_catalog.pg_is_in_recovery()
      AND receiver.status = 'streaming'
      AND receiver.received_tli = receiver.receive_start_tli
$body$;
ALTER FUNCTION framework_read_fence.receiver_timeline() OWNER TO framework_read_fence_observer;
REVOKE ALL ON FUNCTION framework_read_fence.receiver_timeline() FROM PUBLIC;
COMMIT;
