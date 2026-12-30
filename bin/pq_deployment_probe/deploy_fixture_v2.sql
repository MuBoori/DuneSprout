-- Apply only to an explicitly authorized, disposable qualification database.
-- Requires deploy_fixture.sql and framework-db/read-fence-observer.sql.
BEGIN;
SET LOCAL search_path = pg_catalog, pg_temp;
CREATE VIEW public.fw_deploy_route_status_v2 WITH (security_invoker = true) AS
SELECT session_user::text AS session_login,
       current_user::text AS effective_login,
       current_database()::text AS database_name,
       current_setting('transaction_read_only') = 'on' AS read_only,
       pg_is_in_recovery() AS recovery,
       EXISTS (SELECT FROM public.fw_deploy_marker WHERE id = 1) AS baseline,
       EXISTS (SELECT FROM public.fw_deploy_marker WHERE id = 2) AS marker,
       COALESCE((SELECT witness::text FROM public.fw_deploy_marker WHERE id = 1), '') AS baseline_witness,
       COALESCE((SELECT witness::text FROM public.fw_deploy_marker WHERE id = 2), '') AS marker_witness,
       CASE WHEN pg_is_in_recovery() THEN pg_get_wal_replay_pause_state()
            ELSE '' END AS replay_state,
       CASE WHEN NOT pg_is_in_recovery() THEN pg_current_wal_flush_lsn()::text
            ELSE '' END AS flushed,
       COALESCE(pg_last_wal_receive_lsn()::text, '') AS received,
       COALESCE(pg_last_wal_replay_lsn()::text, '') AS replayed,
       (pg_catalog.pg_control_system()).system_identifier AS system_identifier,
       db.oid::bigint AS database_oid,
       CASE WHEN NOT pg_catalog.pg_is_in_recovery()
            THEN pg_catalog.left(pg_catalog.pg_walfile_name(pg_catalog.pg_current_wal_flush_lsn()),8)
            ELSE '' END AS insertion_timeline,
       CASE WHEN pg_catalog.pg_is_in_recovery()
            THEN (pg_catalog.pg_control_checkpoint()).timeline_id::bigint & 4294967295::bigint
            ELSE 0::bigint END AS checkpoint_timeline,
       COALESCE(CASE WHEN pg_catalog.pg_is_in_recovery()
                     THEN framework_read_fence.receiver_timeline() END, 0::bigint) AS receiver_timeline,
       NOT EXISTS (
           SELECT FROM pg_catalog.pg_auth_members AS membership
           JOIN pg_catalog.pg_roles AS login ON login.oid = membership.member
           WHERE login.rolname = session_user
       ) AND NOT EXISTS (
           SELECT FROM pg_roles AS candidate
           WHERE pg_has_role(session_user, candidate.oid, 'SET')
             AND (candidate.rolsuper OR candidate.rolcreaterole OR candidate.rolcreatedb
               OR candidate.rolreplication OR candidate.rolbypassrls
               OR has_schema_privilege(candidate.oid, 'public', 'CREATE,USAGE WITH GRANT OPTION')
               OR has_database_privilege(candidate.oid, current_database(), 'CREATE,TEMP,CONNECT WITH GRANT OPTION')
               OR EXISTS (
                   SELECT FROM (VALUES ('public.fw_deploy_marker'), ('public.fw_deploy_route_status'),
                                      ('public.fw_deploy_route_status_v2')) AS fixture(name)
                   WHERE has_table_privilege(candidate.oid, fixture.name,
                         'INSERT,UPDATE,DELETE,TRUNCATE,REFERENCES,TRIGGER,MAINTAIN,SELECT WITH GRANT OPTION')
                      OR has_any_column_privilege(candidate.oid, fixture.name,
                         'INSERT,UPDATE,REFERENCES,SELECT WITH GRANT OPTION')
               ))
       ) AS fixture_read_only
FROM pg_catalog.pg_database AS db
WHERE db.datname = pg_catalog.current_database();
REVOKE ALL ON public.fw_deploy_route_status_v2 FROM PUBLIC;
COMMIT;
